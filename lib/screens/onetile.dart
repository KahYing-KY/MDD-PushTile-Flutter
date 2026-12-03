import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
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
      reasons.add('Garden navigation & memory accuracy reached $accPct%.');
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
// Singapore Memory Lane Domain Models & Visual Entities
// ===========================================================================
enum _GamePhase { setup, playing, done }

enum _TileKind { grass, path, hedge, pond, bridge }

enum _KeyColor {
  jade('Jade Green', 'J', Color(0xFF2E7D32), Color(0xFFC8E6C9)),
  ruby('Crimson Ruby', 'R', Color(0xFFC62828), Color(0xFFFFCDD2)),
  gold('Imperial Gold', 'G', Color(0xFFD4920B), Color(0xFFFFECB3)),
  sapphire('Sapphire Blue', 'B', Color(0xFF1565C0), Color(0xFFBBDEFB));

  final String label;
  final String shortCode;
  final Color color;
  final Color tint;

  const _KeyColor(this.label, this.shortCode, this.color, this.tint);
}

enum _MemoryCategory {
  marketTreat('Market Treat'),
  culturalHoliday('Cultural Tradition'),
  floraAndFauna('Flora & Fauna'),
  landmark('Singapore Landmark');

  final String label;
  const _MemoryCategory(this.label);
}

enum _MemoryItem {
  // Round 1 — Door 1: Discovering Singapore's Market Treats
  kopi(
    'Kopi Cup',
    'Roasted dark coffee brewed with butter and sugar, poured into a classic kopitiam cup.',
    _MemoryCategory.marketTreat,
    Color(0xFF5D4037),
  ),
  kayaToast(
    'Kaya Toast',
    'Crisp toasted bread spread with fragrant pandan-coconut kaya and a slice of cold butter.',
    _MemoryCategory.marketTreat,
    Color(0xFF8D6E63),
  ),
  pau(
    'Steamed Pau',
    'Soft, fluffy steamed buns with a lucky red dot on top—classic breakfast or tea-time comfort.',
    _MemoryCategory.marketTreat,
    Color(0xFFD84315),
  ),
  mandarin(
    'Mandarin Orange',
    'Sweet citrus fruit shared during festive visits as a symbol of good fortune and warmth.',
    _MemoryCategory.marketTreat,
    Color(0xFFEF6C00),
  ),

  // Round 1 — Door 2: Traditions of Different Cultures & Holidays
  cnyAngBao(
    'CNY Red Packet (Ang Bao)',
    'Crimson envelopes exchanged during Chinese New Year to pass on blessings and good wishes.',
    _MemoryCategory.culturalHoliday,
    Color(0xFFC62828),
  ),
  deepavaliLamp(
    'Deepavali Oil Lamp',
    'Warm glowing clay lamps lit for Deepavali, celebrating light, renewal, and family joy.',
    _MemoryCategory.culturalHoliday,
    Color(0xFFD4920B),
  ),
  hariRayaKetupat(
    'Hari Raya Ketupat',
    'Woven palm-leaf rice parcels served during Hari Raya Aidilfitri alongside open-house feasts.',
    _MemoryCategory.culturalHoliday,
    Color(0xFF2E7D32),
  ),
  midAutumnLantern(
    'Mid-Autumn Lantern',
    'Glowing paper lanterns carried on evening walks under the harvest moon with family and mooncakes.',
    _MemoryCategory.culturalHoliday,
    Color(0xFFE65100),
  ),

  // Round 2: Discover Singapore's Life — Flora and Fauna
  vandaOrchid(
    'Vanda Miss Joaquim',
    'Singapore\'s national hybrid orchid—vibrant rose-purple blooms seen across parks and gardens.',
    _MemoryCategory.floraAndFauna,
    Color(0xFFAD1457),
  ),
  frangipaniFlower(
    'Frangipani Blossom',
    'Creamy white and golden-hearted flowers that drift softly along shady avenues and courtyards.',
    _MemoryCategory.floraAndFauna,
    Color(0xFFF9A825),
  ),
  smoothOtter(
    'Singapore Otter',
    'Playful family otters that swim along Singapore\'s rivers, canals, and coastal waters.',
    _MemoryCategory.floraAndFauna,
    Color(0xFF6D4C41),
  ),
  hornbillBird(
    'Oriental Pied Hornbill',
    'Distinctive black-and-white birds with large curved bills often spotted perched on tall trees.',
    _MemoryCategory.floraAndFauna,
    Color(0xFF37474F),
  ),
  estuarineCrocodile(
    'Estuarine Crocodile',
    'Rare, ancient reptiles of coastal mangroves and wetlands—best admired calmly from afar.',
    _MemoryCategory.floraAndFauna,
    Color(0xFF2E7D32),
  ),
  sundaPangolin(
    'Sunda Pangolin',
    'Shy, scale-covered woodland mammal native to Singapore\'s forested nature reserves.',
    _MemoryCategory.floraAndFauna,
    Color(0xFF8D6E63),
  ),

  // Round 3: Discover Singapore's Landscapes & Landmarks
  kampongGlam(
    'Kampong Glam',
    'Historic quarter known for golden-domed Sultan Mosque, shophouses, textiles, and lively lanes.',
    _MemoryCategory.landmark,
    Color(0xFFD4920B),
  ),
  gardensByTheBay(
    'Gardens by the Bay',
    'Iconic waterfront gardens with towering Supertrees and breezy conservatories beside the bay.',
    _MemoryCategory.landmark,
    Color(0xFF2E7D32),
  ),
  singaporeFlyer(
    'Singapore Flyer',
    'Giant observation wheel offering sweeping views over Marina Bay, city skylines, and the sea.',
    _MemoryCategory.landmark,
    Color(0xFF1565C0),
  ),
  cableCarRide(
    'Mount Faber Cable Car',
    'Scenic cable car glide linking hilltops, harbour views, and Sentosa island.',
    _MemoryCategory.landmark,
    Color(0xFFC62828),
  ),
  natureReserve(
    'Nature Reserves',
    'Lush rainforest trails and boardwalks where city noise fades into bird calls and tall canopy.',
    _MemoryCategory.landmark,
    Color(0xFF1B5E20),
  ),
  marinaBayFront(
    'Marina Bay Waterfront',
    'Scenic promenade around the bay where evening lights reflect on calm waters.',
    _MemoryCategory.landmark,
    Color(0xFF00838F),
  );

  final String name;
  final String description;
  final _MemoryCategory category;
  final Color color;

  const _MemoryItem(this.name, this.description, this.category, this.color);
}

enum _MapObjType { door, key, chest, firecracker, clock, treat, amulet }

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

class _CourtyardDoor {
  final int stage; // 1 = Market Treats Door, 2 = Cultural Traditions Door, 3 = Next Chapter Door
  final String name;
  final String rewardName;
  final int bonusPoints;
  final double bonusSeconds;
  final int x;
  final int y;
  final Color color;
  final bool isHorizontalPass;
  bool opened;

  _CourtyardDoor({
    required this.stage,
    required this.name,
    required this.rewardName,
    required this.bonusPoints,
    required this.bonusSeconds,
    required this.x,
    required this.y,
    required this.color,
    required this.isHorizontalPass,
    this.opened = false,
  });
}

class _MapObject {
  final String uid;
  final _MapObjType type;
  final int x;
  final int y;
  final int stage; // 1, 2, or 3 for linked progression
  final _KeyColor? keyColor;
  final _MemoryItem? treatKind;
  bool collected;

  _MapObject({
    required this.uid,
    required this.type,
    required this.x,
    required this.y,
    this.stage = 1,
    this.keyColor,
    this.treatKind,
    this.collected = false,
  });

  bool get isHazard => type == _MapObjType.firecracker;

  int get zone => (y ~/ 5) * 3 + (x ~/ 5) + 1;
}

class _TreatTask {
  final _MemoryItem kind;
  final int stage;
  bool collected;

  _TreatTask({
    required this.kind,
    required this.stage,
    this.collected = false,
  });
}

class _MemoryNoteInfo {
  final _MemoryItem item;
  final String stageLabel;
  final int pointsAwarded;

  const _MemoryNoteInfo({
    required this.item,
    required this.stageLabel,
    required this.pointsAwarded,
  });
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
    this.lifetime = 1.05,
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
    this.lifetime = 0.70,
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
// Main Screen: Singapore Memory Lane Treasure Walk
// ===========================================================================
class TreasureHuntV2SensorOneTileScreen extends StatefulWidget {
  const TreasureHuntV2SensorOneTileScreen({super.key});

  @override
  State<TreasureHuntV2SensorOneTileScreen> createState() =>
      _TreasureHuntV2SensorOneTileScreenState();
}

class _TreasureHuntV2SensorOneTileScreenState
    extends State<TreasureHuntV2SensorOneTileScreen>
    with SingleTickerProviderStateMixin {
  static const int gridSize = 15;
  static const int maxLevels = 3;
  static const double maxClockSec = 120.0;
  static const int amuletUnlockFullPresses = 5;
  static const double memoryNoteDurationSec = 15.0;
  static const Point<int> spawnPos = Point(2, 2);

  // The single physical / on-screen push tile (input cell 0).
  static const int _tileCell = 0;

  static const double _hallFullDelta = 350.0;
  static const double _fsrFullDelta = 800.0;

  static const Map<String, _MoveDir> _nfcDirectionMap = {};

  late final Ticker _ticker;
  final PushController _input = PushController();
  final Random _rng = Random();
  final PressStats _stats = PressStats();
  final _RandomForestClassifier _rfClassifier = _RandomForestClassifier();

  // ---- Python bridge (pushpoint_bridge.py) ----
  static const String _bridgeBase = 'http://127.0.0.1:5000';
  static const Duration _pollInterval = Duration(milliseconds: 80);
  static const int _staleAfterMs = 1500;
  final http.Client _http = http.Client();
  Timer? _pollTimer;
  bool _polling = false;
  int _failedPolls = 0;
  bool _bridgeReachable = false; // the HTTP bridge answers
  bool _deviceConnected = false; // the bridge has the ESP32 port open
  String _devicePort = '';
  String _deviceError = '';
  bool _sensorsStale = true;

  // Latest readings of the three sensors (shown in the sensor panel)
  int? _hallRaw;
  double? _hallDepth; // 0..1
  bool _hallCal = false;
  int? _fsrRaw;
  double? _fsrDepth; // 0..1
  bool _fsrCal = false;
  bool _fsrPressed = false;
  String _nfcUid = 'None';
  int? _lastNfcEventId;
  int _nfcTapCount = 0;
  DateTime? _lastNfcTapAt;

  double? _hallBaseline;
  double? _fsrBaseline;
  final List<double> _calHallSamples = [];
  final List<double> _calFsrSamples = [];

  bool _sensorSawRelease = false;
  bool _sensorInPress = false;
  double _sensorPeakDepth = 0.0;
  double _sensorDepth = 0.0;
  String _sensorState = 'idle';
  _MoveDir? _sensorPressDir;
  String _lastSensorRouteLabel = 'Manual';

  // Controls, camera & keyboard tracking
  _MoveDir _selectedDir = _MoveDir.right;
  bool _autoAimSensor = false;
  // Hint trail starts OFF by default; unlocked by collecting the Reward Amulet
  bool _showHintPath = false;
  bool _amuletSpawnedThisLevel = false;
  bool _amuletCollectedThisLevel = false;
  int _stageFullPressBaseline = 0;
  bool _followCamera = true;
  bool _isPaused = false;

  // Timed 15-second memory note state
  _MemoryNoteInfo? _activeMemoryNote;
  double _memoryNoteRemainingSec = 0.0;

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
  int _doorsOpened = 0;
  int _treatsCollected = 0;
  int _clocksCollected = 0;
  int _hazardsHit = 0;
  int _hazardsHopped = 0;
  int _totalMoves = 0;
  int _combo = 0;
  int _bestCombo = 0;
  bool _wonAllLevels = false;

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

  _KeyColor _requiredKeyColor = _KeyColor.gold;
  bool _hasMasterKey = false;
  Point<int> _chestPos = const Point(12, 12);

  List<List<_TileKind>> _grid = [];
  List<_CourtyardDoor> _doors = [];
  List<_MapObject> _objects = [];
  List<_TreatTask> _treatList = [];
  List<Point<int>> _solutionPath = [];

  String _feedbackText =
      'Pick a direction with the arrows, then hold the tile to the FULL green bar!';
  Color _feedbackColor = const Color(0xFF00695C);

  double get _targetHoldSec => switch (_mrcLevel) {
        _MrcLevel.mrc3 => 0.6,
        _MrcLevel.mrc4 => 0.8,
        _MrcLevel.mrc5 => 1.0,
      };

  int get _stageFullPresses => max(0, _stats.full - _stageFullPressBaseline);

  int get _remainingLights => (_clockSec / 10.0).ceil().clamp(0, 12);
  int get _currentZone => (_playerY ~/ 5) * 3 + (_playerX ~/ 5) + 1;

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

  _MoveDir get _effectiveSensorDir =>
      _autoAimSensor ? (_hintDir ?? _selectedDir) : _selectedDir;

  String get _levelThemeName => switch (_level) {
        1 => 'Round 1: Food & Cultural Traditions',
        2 => 'Round 2: Singapore Flora & Fauna',
        _ => 'Round 3: Singapore Landmarks',
      };

  String get _levelSubtitle => switch (_level) {
        1 => 'Discover Market Treats, Cultural Holidays & Unlock Next Chapter',
        2 => 'Spot Orchids, Frangipani, Otters, Hornbills & Native Wildlife',
        _ => 'Visit Kampong Glam, Gardens by the Bay, Flyer, Cable Car & Reserves',
      };

  @override
  void initState() {
    super.initState();
    _input.allowed = const [_tileCell];
    _input.onDown = _onInputDown;
    _input.onUp = (cell, _) => _onInputUp(cell);
    HardwareKeyboard.instance.addHandler(_handleHardwareKey);
    _ticker = createTicker(_onTick);
    _buildParkLayout();
    _setupLevel(1);
    _startBridgePolling();
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_handleHardwareKey);
    _pollTimer?.cancel();
    _http.close();
    _ticker.dispose();
    _input.dispose();
    super.dispose();
  }

  // =========================================================================
  // Sensor input from the Python bridge (pushpoint_bridge.py)
  //   GET /api/sensors -> Hall + FSR      GET /api/nfc -> NFC taps (event_id)
  // =========================================================================
  void _startBridgePolling() {
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(_pollInterval, (_) => _pollBridge());
    _pollBridge();
  }

  Future<Map<String, dynamic>?> _getJson(String path) async {
    final res = await _http
        .get(Uri.parse('$_bridgeBase$path'))
        .timeout(const Duration(milliseconds: 700));
    if (res.statusCode != 200) return null;
    final body = jsonDecode(res.body);
    return body is Map<String, dynamic> ? body : null;
  }

  Future<void> _pollBridge() async {
    if (_polling) return;
    _polling = true;

    try {
      final results = await Future.wait([
        _getJson('/api/sensors'),
        _getJson('/api/nfc'),
      ]);
      final sensors = results[0];
      final nfc = results[1];
      if (sensors == null || nfc == null) {
        throw const FormatException('bad bridge reply');
      }
      _failedPolls = 0;
      _applyBridgeData(sensors, nfc);
    } catch (_) {
      _failedPolls++;
      if (_failedPolls >= 3 && _bridgeReachable && mounted) {
        setState(() {
          _bridgeReachable = false;
          _deviceConnected = false;
          _sensorsStale = true;
        });
      }
    } finally {
      _polling = false;
    }
  }

  // Fallback auto-zero (only used while the ESP32 itself is not calibrated).
  void _resetCalibration() {
    _hallBaseline = null;
    _fsrBaseline = null;
    _calHallSamples.clear();
    _calFsrSamples.clear();
    _sensorSawRelease = false;
    _sensorInPress = false;
    _sensorPeakDepth = 0.0;
    _sensorPressDir = null;
  }

  num? _asNum(dynamic v) => v is num ? v : null;

  void _applyBridgeData(Map<String, dynamic> s, Map<String, dynamic> n) {
    if (!mounted) return;

    // ---------- Hall + FSR (from /api/sensors) ----------
    final deviceConnected = s['connected'] == true;
    final hallRaw = _asNum(s['hall_raw'])?.toInt();
    final fsrRaw = _asNum(s['fsr_raw'])?.toInt();
    final hallPct = _asNum(s['hall_depth_pct'])?.toDouble();
    final hallCal = s['hall_calibrated'] == true;
    final fsrCal = s['fsr_calibrated'] == true;
    final fsrPressed = s['fsr_pressed'] == true;
    final updated = DateTime.tryParse((s['last_updated'] ?? '').toString());
    final stale = !deviceConnected ||
        hallRaw == null ||
        fsrRaw == null ||
        updated == null ||
        DateTime.now().toUtc().difference(updated.toUtc()).inMilliseconds >
            _staleAfterMs;

    double? hallDepth;
    double? fsrDepth;
    if (!stale && hallRaw != null && fsrRaw != null) {
      // Hall: use the ESP32's calibrated depth when available, otherwise
      // fall back to an automatic zero from the first 10 samples.
      if (hallCal && hallPct != null) {
        hallDepth = (hallPct / 100.0).clamp(0.0, 1.0);
      } else if (_hallBaseline != null) {
        hallDepth =
            ((hallRaw - _hallBaseline!).abs() / _hallFullDelta).clamp(0.0, 1.0);
      } else {
        _calHallSamples.add(hallRaw.toDouble());
        if (_calHallSamples.length >= 10) {
          _hallBaseline =
              _calHallSamples.reduce((a, b) => a + b) / _calHallSamples.length;
        }
      }
      // FSR: calibrated -> the ESP32's pressed flag, else automatic zero.
      if (fsrCal) {
        fsrDepth = fsrPressed ? 1.0 : 0.0;
      } else if (_fsrBaseline != null) {
        fsrDepth = ((fsrRaw - _fsrBaseline!).clamp(0.0, double.infinity) /
                _fsrFullDelta)
            .clamp(0.0, 1.0);
      } else {
        _calFsrSamples.add(fsrRaw.toDouble());
        if (_calFsrSamples.length >= 10) {
          _fsrBaseline =
              _calFsrSamples.reduce((a, b) => a + b) / _calFsrSamples.length;
        }
      }
    }

    final ready = hallDepth != null || fsrDepth != null;
    final depth = max(hallDepth ?? 0.0, fsrDepth ?? 0.0);
    final state = depth >= 0.85
        ? 'full'
        : depth >= 0.40
            ? 'half'
            : depth < 0.20
                ? 'released'
                : 'rising';
    final routedDir = _effectiveSensorDir;
    final routeLabel = _autoAimSensor
        ? 'Auto-Aim ${routedDir.label}'
        : 'Manual ${routedDir.label}';

    // ---------- NFC (from /api/nfc, event based) ----------
    final nfcEventId = _asNum(n['event_id'])?.toInt() ?? 0;
    final nfcUidRaw = (n['uid'] ?? '').toString().trim();
    String? newTapUid;
    final lastId = _lastNfcEventId;
    if (lastId == null || nfcEventId < lastId) {
      // First poll, or the bridge restarted: never replay an old tap.
      _lastNfcEventId = nfcEventId;
    } else if (nfcEventId > lastId) {
      _lastNfcEventId = nfcEventId;
      if (nfcUidRaw.isNotEmpty) newTapUid = nfcUidRaw;
    }

    setState(() {
      _bridgeReachable = true;
      _deviceConnected = deviceConnected;
      _devicePort = (s['serial_port'] ?? '').toString();
      _deviceError = (s['last_error'] ?? '').toString();
      _sensorsStale = stale;
      _hallRaw = hallRaw;
      _fsrRaw = fsrRaw;
      _hallCal = hallCal;
      _fsrCal = fsrCal;
      _fsrPressed = fsrPressed;
      _hallDepth = hallDepth;
      _fsrDepth = fsrDepth;
      _nfcUid = nfcUidRaw.isEmpty ? 'None' : nfcUidRaw;
      if (ready) {
        _sensorDepth = depth;
        _sensorState = state;
        _lastSensorRouteLabel = routeLabel;
      } else {
        _sensorDepth = 0.0;
        _sensorState = 'idle';
      }
      if (newTapUid != null) {
        _nfcTapCount++;
        _lastNfcTapAt = DateTime.now();
      }
    });

    // Ignore input while paused or while a 15-second memory note is open.
    // Also drop any half-finished press, so the tile must be released before
    // the next press counts (no phantom press when the note closes).
    if (_phase != _GamePhase.playing ||
        _isPaused ||
        _activeMemoryNote != null) {
      _sensorSawRelease = false;
      _sensorInPress = false;
      _sensorPeakDepth = 0.0;
      _sensorPressDir = null;
      return;
    }

    // An NFC tap counts as one FULL press toward that tag's tile
    // (see _nfcDirectionMap) or toward the currently aimed direction.
    final tapUid = newTapUid;
    if (tapUid != null) {
      final nfcDir = _nfcDirectionMap[tapUid.toUpperCase()] ?? routedDir;
      _handleResolvedPress(PressResult.full, dir: nfcDir, source: 'NFC');
      return;
    }

    if (!ready) return;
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
      if (!_sensorInPress) _sensorPressDir = routedDir;
      _sensorInPress = true;
      if (depth > _sensorPeakDepth) _sensorPeakDepth = depth;
    }
  }

  // =========================================================================
  // Keyboard: Space / Enter / 1 = the single tile (hold to FULL).
  // Arrow keys or WASD only AIM the cat (tap), they do not move it.
  // =========================================================================
  bool _isTileKey(LogicalKeyboardKey key) =>
      key == LogicalKeyboardKey.space ||
      key == LogicalKeyboardKey.enter ||
      key == LogicalKeyboardKey.numpadEnter ||
      key == LogicalKeyboardKey.digit1 ||
      key == LogicalKeyboardKey.numpad1;

  _MoveDir? _aimDirForKey(LogicalKeyboardKey key) {
    if (key == LogicalKeyboardKey.arrowLeft || key == LogicalKeyboardKey.keyA) {
      return _MoveDir.left;
    }
    if (key == LogicalKeyboardKey.arrowUp || key == LogicalKeyboardKey.keyW) {
      return _MoveDir.up;
    }
    if (key == LogicalKeyboardKey.arrowDown || key == LogicalKeyboardKey.keyS) {
      return _MoveDir.down;
    }
    if (key == LogicalKeyboardKey.arrowRight || key == LogicalKeyboardKey.keyD) {
      return _MoveDir.right;
    }
    return null;
  }

  bool _handleHardwareKey(KeyEvent event) {
    if (_phase != _GamePhase.playing || _isPaused || _activeMemoryNote != null) {
      return false;
    }

    final aim = _aimDirForKey(event.logicalKey);
    if (aim != null) {
      if (event is KeyDownEvent) {
        setState(() {
          _selectedDir = aim;
          _autoAimSensor = false;
        });
      }
      return true;
    }

    if (!_isTileKey(event.logicalKey)) return false;
    if (event is KeyRepeatEvent) return true;

    final set = _heldKeysByCell[_tileCell]!;
    if (event is KeyDownEvent) {
      if (set.contains(event.logicalKey)) return true;
      set.add(event.logicalKey);
      _onInputDown(_tileCell);
      return true;
    }
    if (event is KeyUpEvent) {
      set.remove(event.logicalKey);
      if (set.isEmpty) {
        _onInputUp(_tileCell);
      }
      return true;
    }
    return false;
  }

  // =========================================================================
  // 3x3 Singapore Memory Lane Layout with 3 Linked Doors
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

    const openBridges = <Point<int>>[
      Point(2, 5), // Region A: Zone 1 <-> Zone 4
      Point(10, 2), // Region B: Zone 2 <-> Zone 3
      Point(7, 5), // Region B: Zone 2 <-> Zone 5
      Point(12, 5), // Region B: Zone 3 <-> Zone 6
      Point(10, 7), // Region B: Zone 5 <-> Zone 6
      Point(5, 12), // Region C: Zone 7 <-> Zone 8
      // Doorway tiles (passable once unlocked):
      Point(5, 2), // Door 1: Market Treats Door (Region A -> B)
      Point(7, 10), // Door 2: Cultural Traditions Door (Region B -> C)
      Point(10, 12), // Door 3: Next Chapter Door (Region C -> D)
    ];
    for (final p in openBridges) {
      _grid[p.y][p.x] = _TileKind.bridge;
    }

    const ponds = <Point<int>>[
      Point(1, 4),
      Point(9, 1),
      Point(13, 1),
      Point(1, 9),
      Point(9, 9),
      Point(13, 9),
      Point(1, 13),
      Point(6, 13),
      Point(13, 11),
    ];
    for (final p in ponds) {
      _grid[p.y][p.x] = _TileKind.pond;
    }

    const grassSpots = <Point<int>>[
      Point(4, 1),
      Point(6, 1),
      Point(11, 3),
      Point(3, 6),
      Point(6, 8),
      Point(11, 6),
      Point(4, 11),
      Point(8, 13),
      Point(11, 13),
    ];
    for (final p in grassSpots) {
      _grid[p.y][p.x] = _TileKind.grass;
    }
  }

  bool _isWalkableBase(int x, int y) {
    if (x < 0 || y < 0 || x >= gridSize || y >= gridSize) return false;
    final t = _grid[y][x];
    return t == _TileKind.path ||
        t == _TileKind.grass ||
        t == _TileKind.bridge;
  }

  _CourtyardDoor? _doorAt(int x, int y) {
    for (final d in _doors) {
      if (d.x == x && d.y == y) return d;
    }
    return null;
  }

  bool _isDoorReady(_CourtyardDoor door) {
    if (door.opened) return true;
    if (door.stage == 1) {
      return _treatList
          .where((t) => t.stage == 1)
          .every((t) => t.collected);
    }
    if (door.stage == 2) {
      return _treatList
          .where((t) => t.stage == 2)
          .every((t) => t.collected);
    }
    return _hasMasterKey;
  }

  int _remainingForStage(int stage) {
    return _treatList.where((t) => t.stage == stage && !t.collected).length;
  }

  bool _isWalkable(int x, int y) {
    if (!_isWalkableBase(x, y)) return false;
    final door = _doorAt(x, y);
    if (door != null && !door.opened && !_isDoorReady(door)) {
      return false;
    }
    return true;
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

  void _spawnBurst(double wx, double wy, Color primary, {int count = 16}) {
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
        size: 3.2 + _rng.nextDouble() * 3.5,
      ));
    }
  }

  List<Point<int>> _collectRegionSpots(Set<int> zones,
      {bool avoidSpawnAndBridges = true}) {
    final spots = <Point<int>>[];
    for (int y = 1; y < gridSize - 1; y++) {
      for (int x = 1; x < gridSize - 1; x++) {
        if (!_isWalkableBase(x, y)) continue;
        if (_grid[y][x] == _TileKind.bridge) continue;
        final zone = (y ~/ 5) * 3 + (x ~/ 5) + 1;
        if (!zones.contains(zone)) continue;
        if (x == spawnPos.x && y == spawnPos.y) continue;
        if (x == _chestPos.x && y == _chestPos.y) continue;
        if (avoidSpawnAndBridges &&
            (x - spawnPos.x).abs() + (y - spawnPos.y).abs() <= 1) {
          continue;
        }
        spots.add(Point(x, y));
      }
    }
    spots.shuffle(_rng);
    return spots;
  }

  /// Checks whether [goal] can be reached from [start] using ONLY full-press
  /// 2-tile strides (matching [_movePlayerInDirection] when [isFull == true]).
  bool _canReachWithFullPresses(
    Point<int> start,
    Point<int> goal, {
    Set<Point<int>> extraHazards = const <Point<int>>{},
  }) {
    if (start == goal) return true;

    bool hasHazardAt(int x, int y) {
      if (extraHazards.contains(Point(x, y))) return true;
      for (final o in _objects) {
        if (!o.collected && o.isHazard && o.x == x && o.y == y) return true;
      }
      return false;
    }

    final queue = <Point<int>>[start];
    final visited = <Point<int>>{start};

    while (queue.isNotEmpty) {
      final curr = queue.removeAt(0);
      if (curr == goal) return true;

      for (final dir in _MoveDir.values) {
        final s1x = curr.x + dir.dx;
        final s1y = curr.y + dir.dy;
        if (!_isWalkableBase(s1x, s1y)) continue;

        final door1 = _doorAt(s1x, s1y);
        if (door1 != null && !door1.opened && !_isDoorReady(door1)) {
          continue;
        }

        final obj1 = _objectAt(s1x, s1y);
        if (obj1 != null && obj1.type == _MapObjType.chest && !_hasMasterKey) {
          continue;
        }

        final s2x = curr.x + dir.dx * 2;
        final s2y = curr.y + dir.dy * 2;
        final door2 = _doorAt(s2x, s2y);
        final step2LockedDoor =
            door2 != null && !door2.opened && !_isDoorReady(door2);
        final obj2 =
            _isWalkableBase(s2x, s2y) ? _objectAt(s2x, s2y) : null;
        final step2LockedChest =
            obj2 != null && obj2.type == _MapObjType.chest && !_hasMasterKey;
        final step2HazardBrake =
            _isWalkableBase(s2x, s2y) && hasHazardAt(s2x, s2y);

        final canStep2 = _isWalkableBase(s2x, s2y) &&
            !step2LockedDoor &&
            !step2LockedChest &&
            !step2HazardBrake;

        final next = canStep2 ? Point(s2x, s2y) : Point(s1x, s1y);
        if (next == goal) return true;
        if (visited.add(next)) {
          queue.add(next);
        }
      }
    }

    return false;
  }

  /// Picks a spot from [spots] that is reachable from [origin] using only
  /// full presses, and (when [isHazard] is true) does not block full-press
  /// reachability to any objective in [mustStillReach].
  Point<int>? _takeFullPressSpot(
    List<Point<int>> spots, {
    required Point<int> origin,
    List<Point<int>> mustStillReach = const <Point<int>>[],
    bool isHazard = false,
  }) {
    final extraHazards = isHazard ? <Point<int>>{} : null;
    for (int i = spots.length - 1; i >= 0; i--) {
      final candidate = spots[i];
      if (!_canReachWithFullPresses(origin, candidate)) continue;

      if (isHazard && extraHazards != null) {
        extraHazards
          ..clear()
          ..add(candidate);
        final blocksTarget = mustStillReach.any(
          (target) => !_canReachWithFullPresses(
            origin,
            target,
            extraHazards: extraHazards,
          ),
        );
        if (blocksTarget) continue;
      }

      spots.removeAt(i);
      return candidate;
    }
    return null;
  }

  void _setupLevel(int levelNum) {
    _level = levelNum;
    _stageFullPressBaseline = _stats.full;
    _playerX = spawnPos.x;
    _playerY = spawnPos.y;
    _snapVisualToPlayer();
    _popups.clear();
    _particles.clear();
    _selectedDir = _MoveDir.right;
    _hasMasterKey = false;
    _showHintPath = false;
    _amuletSpawnedThisLevel = false;
    _amuletCollectedThisLevel = false;
    _activeMemoryNote = null;
    _memoryNoteRemainingSec = 0.0;
    _objects = [];
    _treatList = [];
    _chestPos = const Point(12, 12);

    // 3 distinct doors per round:
    // Door 1: Market Treats / Flora / Landmarks intro
    // Door 2: Cultural Traditions & Holidays / Wildlife / Scenic Spots
    // Door 3: Next Chapter Gate
    _doors = switch (levelNum) {
      1 => [
          _CourtyardDoor(
            stage: 1,
            name: 'Singapore Market Treats Door',
            rewardName: 'Kopitiam Memory Stamp',
            bonusPoints: 15,
            bonusSeconds: 15.0,
            x: 5,
            y: 2,
            color: const Color(0xFF2E7D32),
            isHorizontalPass: true,
          ),
          _CourtyardDoor(
            stage: 2,
            name: 'Cultural Traditions Door',
            rewardName: 'Festive Heritage Blessing',
            bonusPoints: 20,
            bonusSeconds: 15.0,
            x: 7,
            y: 10,
            color: const Color(0xFFC62828),
            isHorizontalPass: false,
          ),
          _CourtyardDoor(
            stage: 3,
            name: 'Next Chapter Gate',
            rewardName: 'Chapter Key Token',
            bonusPoints: 25,
            bonusSeconds: 10.0,
            x: 10,
            y: 12,
            color: const Color(0xFFD4920B),
            isHorizontalPass: true,
          ),
        ],
      2 => [
          _CourtyardDoor(
            stage: 1,
            name: 'Singapore Flora Door',
            rewardName: 'Orchid Garden Badge',
            bonusPoints: 15,
            bonusSeconds: 15.0,
            x: 5,
            y: 2,
            color: const Color(0xFF2E7D32),
            isHorizontalPass: true,
          ),
          _CourtyardDoor(
            stage: 2,
            name: 'Singapore Fauna Door',
            rewardName: 'Wildlife Watcher Charm',
            bonusPoints: 20,
            bonusSeconds: 15.0,
            x: 7,
            y: 10,
            color: const Color(0xFF00796B),
            isHorizontalPass: false,
          ),
          _CourtyardDoor(
            stage: 3,
            name: 'Next Chapter Gate',
            rewardName: 'Nature Sanctuary Pass',
            bonusPoints: 25,
            bonusSeconds: 10.0,
            x: 10,
            y: 12,
            color: const Color(0xFFD4920B),
            isHorizontalPass: true,
          ),
        ],
      _ => [
          _CourtyardDoor(
            stage: 1,
            name: 'Heritage Quarters Door',
            rewardName: 'Kampong Glam Keepsake',
            bonusPoints: 15,
            bonusSeconds: 15.0,
            x: 5,
            y: 2,
            color: const Color(0xFFD4920B),
            isHorizontalPass: true,
          ),
          _CourtyardDoor(
            stage: 2,
            name: 'Skyline & Bay Door',
            rewardName: 'Marina Bay Postcard',
            bonusPoints: 20,
            bonusSeconds: 15.0,
            x: 7,
            y: 10,
            color: const Color(0xFF1565C0),
            isHorizontalPass: false,
          ),
          _CourtyardDoor(
            stage: 3,
            name: 'Next Chapter Gate',
            rewardName: 'Grand Memory Key',
            bonusPoints: 25,
            bonusSeconds: 10.0,
            x: 10,
            y: 12,
            color: const Color(0xFFC62828),
            isHorizontalPass: true,
          ),
        ],
    };

    final keyColors = [_KeyColor.gold, _KeyColor.jade, _KeyColor.ruby];
    _requiredKeyColor = keyColors[(levelNum - 1) % keyColors.length];

    // Stage 1 items (unlock Door 1) & Stage 2 items (unlock Door 2)
    final stage1Items = switch (levelNum) {
      1 => [_MemoryItem.kopi, _MemoryItem.kayaToast],
      2 => [_MemoryItem.vandaOrchid, _MemoryItem.frangipaniFlower],
      _ => [_MemoryItem.kampongGlam, _MemoryItem.natureReserve],
    };

    final stage2Items = switch (levelNum) {
      1 => [_MemoryItem.cnyAngBao, _MemoryItem.deepavaliLamp],
      2 => [_MemoryItem.smoothOtter, _MemoryItem.hornbillBird],
      _ => [_MemoryItem.gardensByTheBay, _MemoryItem.singaporeFlyer],
    };

    int uid = 0;
    final door1Pos = Point(_doors[0].x, _doors[0].y);
    final door2Pos = Point(_doors[1].x, _doors[1].y);
    final door3Pos = Point(_doors[2].x, _doors[2].y);

    // Region A (Zones 1 & 4): Stage-1 Items -> Unlocks Door 1 (full-press reachable)
    final regionASpots = _collectRegionSpots({1, 4});
    final stage1Objs = <_MapObject>[];
    for (int i = 0; i < stage1Items.length; i++) {
      final p = _takeFullPressSpot(regionASpots, origin: spawnPos) ??
          (regionASpots.isNotEmpty ? regionASpots.removeLast() : spawnPos);
      final kind = stage1Items[i];
      _treatList.add(_TreatTask(kind: kind, stage: 1));
      final obj = _MapObject(
        uid: 'item1_${uid++}',
        type: _MapObjType.treat,
        x: p.x,
        y: p.y,
        stage: 1,
        treatKind: kind,
      );
      stage1Objs.add(obj);
      _objects.add(obj);
    }

    // Ensure Door 1 is reachable using only full presses once stage-1 items are collected
    for (final o in stage1Objs) {
      o.collected = true;
    }
    if (!_canReachWithFullPresses(spawnPos, door1Pos) &&
        stage1Objs.isNotEmpty) {
      final fallback = _takeFullPressSpot(
        _collectRegionSpots({1, 4}, avoidSpawnAndBridges: false),
        origin: spawnPos,
      );
      if (fallback != null) {
        final lastObj = stage1Objs.last;
        _objects.remove(lastObj);
        final replacement = _MapObject(
          uid: lastObj.uid,
          type: lastObj.type,
          x: fallback.x,
          y: fallback.y,
          stage: lastObj.stage,
          treatKind: lastObj.treatKind,
          collected: true,
        );
        stage1Objs[stage1Objs.length - 1] = replacement;
        _objects.add(replacement);
      }
    }
    for (final o in stage1Objs) {
      o.collected = false;
    }

    // Region B (Zones 2, 3, 5, 6): Stage-2 Items -> Unlocks Door 2 (full-press reachable)
    final regionBSpots = _collectRegionSpots({2, 3, 5, 6});
    final stage2Objs = <_MapObject>[];
    for (int i = 0; i < stage2Items.length; i++) {
      final p = _takeFullPressSpot(regionBSpots, origin: door1Pos) ??
          (regionBSpots.isNotEmpty ? regionBSpots.removeLast() : door1Pos);
      final kind = stage2Items[i];
      _treatList.add(_TreatTask(kind: kind, stage: 2));
      final obj = _MapObject(
        uid: 'item2_${uid++}',
        type: _MapObjType.treat,
        x: p.x,
        y: p.y,
        stage: 2,
        treatKind: kind,
      );
      stage2Objs.add(obj);
      _objects.add(obj);
    }

    // Region C (Zones 7 & 8): Master Key -> Unlocks Door 3 (Next Chapter Gate)
    final regionCSpots = _collectRegionSpots({7, 8});
    Point<int>? keyPos;
    if (regionCSpots.isNotEmpty) {
      keyPos = _takeFullPressSpot(regionCSpots, origin: door2Pos) ??
          regionCSpots.removeLast();
      _objects.add(_MapObject(
        uid: 'key_${uid++}',
        type: _MapObjType.key,
        x: keyPos.x,
        y: keyPos.y,
        stage: 3,
        keyColor: _requiredKeyColor,
      ));
    }

    // Region D (Zone 9): Chapter Chest
    _objects.add(_MapObject(
      uid: 'chest_${uid++}',
      type: _MapObjType.chest,
      x: _chestPos.x,
      y: _chestPos.y,
      stage: 4,
      keyColor: _requiredKeyColor,
    ));

    // Pocket Watches (+15s) placed on full-press-reachable spots
    final watchOrigins = [spawnPos, door1Pos, door2Pos];
    final watchPools = [regionASpots, regionBSpots, regionCSpots];
    for (int i = 0; i < watchPools.length; i++) {
      final pool = watchPools[i];
      if (pool.isNotEmpty) {
        final p = _takeFullPressSpot(pool, origin: watchOrigins[i]);
        if (p != null) {
          _objects.add(_MapObject(
            uid: 'clock_${uid++}',
            type: _MapObjType.clock,
            x: p.x,
            y: p.y,
          ));
        }
      }
    }

    // Festive Firecrackers — only placed where they do NOT block full-press
    // reachability to any required objective, door, or the chest.
    bool nearDoorOrBridge(Point<int> p) {
      for (final d in _doors) {
        if ((p.x - d.x).abs() + (p.y - d.y).abs() <= 1) return true;
      }
      return p.x == 5 || p.x == 10 || p.y == 5 || p.y == 10;
    }

    final stage1Targets = [
      ...stage1Objs.map((o) => Point(o.x, o.y)),
      door1Pos,
    ];
    final stage2Targets = [
      ...stage2Objs.map((o) => Point(o.x, o.y)),
      door2Pos,
    ];
    final stage3Targets = [
      if (keyPos != null) keyPos,
      door3Pos,
      _chestPos,
    ];

    void addSafeHazards(
      List<Point<int>> pool,
      int maxCount,
      Point<int> origin,
      List<Point<int>> targets,
    ) {
      int placed = 0;
      final candidates = pool.where((p) => !nearDoorOrBridge(p)).toList();
      for (final p in candidates) {
        if (placed >= maxCount) break;
        final taken = _takeFullPressSpot(
          [p],
          origin: origin,
          mustStillReach: targets,
          isHazard: true,
        );
        if (taken != null) {
          pool.remove(taken);
          _objects.add(_MapObject(
            uid: 'haz_${uid++}',
            type: _MapObjType.firecracker,
            x: taken.x,
            y: taken.y,
          ));
          placed++;
        }
      }
    }

    addSafeHazards(regionASpots, 1, spawnPos, stage1Targets);
    addSafeHazards(regionBSpots, 2 + levelNum, door1Pos, stage2Targets);
    addSafeHazards(
      regionCSpots,
      1 + (levelNum > 1 ? 1 : 0),
      door2Pos,
      stage3Targets,
    );

    _recomputeRoute();
  }

  void _spawnRewardAmuletNearPlayer() {
    if (_amuletSpawnedThisLevel || _amuletCollectedThisLevel) return;
    _amuletSpawnedThisLevel = true;

    final origin = Point(_playerX, _playerY);
    Point<int>? bestSpot;
    int bestDist = 9999;

    for (int radius = 1; radius <= 4; radius++) {
      for (int dy = -radius; dy <= radius; dy++) {
        for (int dx = -radius; dx <= radius; dx++) {
          if (dx == 0 && dy == 0) continue;
          final tx = _playerX + dx;
          final ty = _playerY + dy;
          if (!_isWalkableBase(tx, ty)) continue;
          if (_doorAt(tx, ty) != null) continue;
          if (tx == _chestPos.x && ty == _chestPos.y) continue;
          if (_objectAt(tx, ty) != null) continue;
          final candidate = Point(tx, ty);
          if (!_canReachWithFullPresses(origin, candidate)) continue;
          final dist = dx.abs() + dy.abs();
          if (dist < bestDist) {
            bestDist = dist;
            bestSpot = candidate;
          }
        }
      }
      if (bestSpot != null) break;
    }

    if (bestSpot != null) {
      _objects.add(_MapObject(
        uid: 'amulet_$_level',
        type: _MapObjType.amulet,
        x: bestSpot.x,
        y: bestSpot.y,
      ));
      _spawnPopup(
        bestSpot.x + 0.5,
        bestSpot.y + 0.2,
        'HINT AMULET!',
        const Color(0xFFD4A017),
      );
      _spawnBurst(
        bestSpot.x + 0.5,
        bestSpot.y + 0.5,
        const Color(0xFFFFD54F),
        count: 18,
      );
      _feedbackText =
          '$amuletUnlockFullPresses Full Presses reached this stage! A golden Hint Amulet appeared nearby — walk over it to light up the hint trail!';
      _feedbackColor = const Color(0xFF9A6700);
    }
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
        if (cameFrom.containsKey(next)) continue;
        final canEnter = next == goal
            ? _isWalkableBase(next.x, next.y)
            : _isWalkable(next.x, next.y);
        if (!canEnter) continue;
        if (avoidHazards && next != goal) {
          final obj = _objectAt(next.x, next.y);
          if (obj != null && obj.isHazard) continue;
        }
        cameFrom[next] = curr;
        queue.add(next);
      }
    }

    if (!cameFrom.containsKey(goal)) {
      if (avoidHazards) return _bfsPath(start, goal, avoidHazards: false);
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

  Point<int> _currentGoalTile() {
    final start = Point(_playerX, _playerY);

    Point<int>? nearestOf(Iterable<_MapObject> candidates) {
      Point<int>? best;
      int bestDist = 9999;
      for (final o in candidates) {
        final d = (o.x - start.x).abs() + (o.y - start.y).abs();
        if (d < bestDist) {
          bestDist = d;
          best = Point(o.x, o.y);
        }
      }
      return best;
    }

    final door1 = _doors[0];
    if (!door1.opened) {
      final s1 = _objects.where(
          (o) => !o.collected && o.type == _MapObjType.treat && o.stage == 1);
      return nearestOf(s1) ?? Point(door1.x, door1.y);
    }

    final door2 = _doors[1];
    if (!door2.opened) {
      final s2 = _objects.where(
          (o) => !o.collected && o.type == _MapObjType.treat && o.stage == 2);
      return nearestOf(s2) ?? Point(door2.x, door2.y);
    }

    final door3 = _doors[2];
    if (!door3.opened) {
      if (!_hasMasterKey) {
        final keys =
            _objects.where((o) => !o.collected && o.type == _MapObjType.key);
        return nearestOf(keys) ?? Point(door3.x, door3.y);
      }
      return Point(door3.x, door3.y);
    }

    return _chestPos;
  }

  void _recomputeRoute() {
    final start = Point(_playerX, _playerY);
    final goal = _currentGoalTile();
    _solutionPath = _bfsPath(start, goal);
  }

  // =========================================================================
  // Paged Senior-Friendly Tutorial Dialog (One Step per Page)
  // =========================================================================
  Future<void> _showInstructionsDialog({bool isFirstLaunch = false}) async {
    setState(() => _isPaused = true);
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) {
        int pageIndex = 0;
        const int totalPages = 5;

        return StatefulBuilder(
          builder: (context, setDialogState) {
            Widget buildPageContent() {
              switch (pageIndex) {
                case 0:
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _tutorialBadge(
                        icon: Icons.pets_rounded,
                        color: const Color(0xFFE65100),
                        label: 'Page 1 of 5 • Meet Your Companion',
                      ),
                      const SizedBox(height: 12),
                      Row(
                        children: [
                          SizedBox(
                            width: 72,
                            height: 72,
                            child: CustomPaint(
                              painter: _MiniCharacterPainter(
                                facing: _MoveDir.right,
                                animTime: 0.4,
                              ),
                            ),
                          ),
                          const SizedBox(width: 14),
                          const Expanded(
                            child: Text(
                              'A stroll down Singapore memory lane with your chubby cat!',
                              style: TextStyle(
                                fontSize: 16.5,
                                fontWeight: FontWeight.bold,
                                color: Color(0xFF4E2A1E),
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 14),
                      const Text(
                        '• Round 1: Market treats & cultural holidays (CNY, Deepavali, Hari Raya, Mid-Autumn).\n'
                        '• Round 2: Singapore flora & fauna (orchids, frangipani, otters, hornbills & more).\n'
                        '• Round 3: Singapore landmarks (Kampong Glam, Gardens by the Bay, Flyer, Cable Car & Nature Reserves).',
                        style: TextStyle(fontSize: 15, height: 1.5),
                      ),
                    ],
                  );

                case 1:
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _tutorialBadge(
                        icon: Icons.pan_tool_rounded,
                        color: const Color(0xFF2E7D32),
                        label: 'Page 2 of 5 • How to Move (Full Push)',
                      ),
                      const SizedBox(height: 14),
                      Container(
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: const Color(0xFFE8F5E9),
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(color: Colors.green.shade400),
                        ),
                        child: Text(
                          'Hold the tile (or Space / Enter / 1) until the bar reaches FULL (${_targetHoldSec.toStringAsFixed(1)}s).',
                          style: const TextStyle(
                            fontSize: 15.5,
                            fontWeight: FontWeight.bold,
                            color: Color(0xFF1B5E20),
                            height: 1.45,
                          ),
                        ),
                      ),
                      const SizedBox(height: 14),
                      const Text(
                        '• Choose which way to go with the arrow buttons (or arrow keys / WASD), or switch on Auto-Aim so your cat heads for the next goal.\n'
                        '• Every round is laid out so you can complete it using only FULL pushes (2-tile strides).\n'
                        '• A FULL push also lets your cat hop safely over firecrackers for +5 bonus points.',
                        style: TextStyle(fontSize: 15, height: 1.5),
                      ),
                    ],
                  );

                case 2:
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _tutorialBadge(
                        icon: Icons.auto_awesome_rounded,
                        color: const Color(0xFFD4920B),
                        label: 'Page 3 of 5 • Hint Amulet & Trail',
                      ),
                      const SizedBox(height: 14),
                      Row(
                        children: [
                          SizedBox(
                            width: 56,
                            height: 56,
                            child: CustomPaint(
                              painter: _MiniObjectPainter(
                                type: _MapObjType.amulet,
                              ),
                            ),
                          ),
                          const SizedBox(width: 12),
                          const Expanded(
                            child: Text(
                              'The hint trail is off at the start so you can explore freely.',
                              style: TextStyle(
                                fontSize: 15.5,
                                fontWeight: FontWeight.bold,
                                color: Color(0xFF4E2A1E),
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 14),
                      const Text(
                        '• After $amuletUnlockFullPresses full presses in a stage (in any direction), a golden Hint Amulet appears near your cat.\n'
                        '• Walk over the amulet to collect it and turn on the glowing hint trail toward your next goal.',
                        style: TextStyle(fontSize: 15, height: 1.5),
                      ),
                    ],
                  );

                case 3:
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _tutorialBadge(
                        icon: Icons.note_alt_rounded,
                        color: const Color(0xFF1565C0),
                        label: 'Page 4 of 5 • Memory Notes (15s)',
                      ),
                      const SizedBox(height: 14),
                      Row(
                        children: [
                          SizedBox(
                            width: 56,
                            height: 56,
                            child: CustomPaint(
                              painter: _MiniObjectPainter(
                                type: _MapObjType.treat,
                                treatKind: _MemoryItem.kopi,
                              ),
                            ),
                          ),
                          const SizedBox(width: 12),
                          const Expanded(
                            child: Text(
                              'Each discovery pops up a short memory card.',
                              style: TextStyle(
                                fontSize: 15.5,
                                fontWeight: FontWeight.bold,
                                color: Color(0xFF4E2A1E),
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 14),
                      const Text(
                        '• Whenever you pick up a treat, tradition, wildlife item, or landmark, a brief note appears with its name and story.\n'
                        '• It automatically closes after 15 seconds—or tap "Continue" whenever you are ready.',
                        style: TextStyle(fontSize: 15, height: 1.5),
                      ),
                    ],
                  );

                default:
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _tutorialBadge(
                        icon: Icons.door_front_door_rounded,
                        color: const Color(0xFFC62828),
                        label: 'Page 5 of 5 • Three Doors & Chapter Key',
                      ),
                      const SizedBox(height: 12),
                      _guideElementRow(
                        _MiniObjectPainter(
                          type: _MapObjType.door,
                          doorColor: const Color(0xFF2E7D32),
                        ),
                        'First & Second Doors',
                        'Collect each section\'s items to unlock the first door (treats/flora/landmarks) and second door (traditions/fauna/bay).',
                      ),
                      _guideElementRow(
                        _MiniObjectPainter(
                          type: _MapObjType.key,
                          keyColor: _KeyColor.gold,
                        ),
                        'Key & Third Door (Next Chapter)',
                        'Pick up the key to open the third door, unlock the chapter chest, and move on to the next round.',
                      ),
                      _guideElementRow(
                        _MiniObjectPainter(type: _MapObjType.clock),
                        'Pocket Watch (+15s) & Firecrackers',
                        'Watches add 15 seconds. Hop over firecrackers with a FULL push for +5 points.',
                      ),
                    ],
                  );
              }
            }

            return AlertDialog(
              backgroundColor: const Color(0xFFFFFBF2),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(24),
                side: const BorderSide(color: Color(0xFF8D5524), width: 2.5),
              ),
              titlePadding: const EdgeInsets.fromLTRB(22, 18, 22, 8),
              contentPadding: const EdgeInsets.fromLTRB(22, 8, 22, 12),
              title: Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: const Color(0xFF5D2A18),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: const Icon(Icons.menu_book_rounded,
                        color: Color(0xFFFFE082), size: 24),
                  ),
                  const SizedBox(width: 12),
                  const Expanded(
                    child: Text(
                      'How to Play — Memory Lane Walk',
                      style: TextStyle(
                        fontSize: 19,
                        fontWeight: FontWeight.bold,
                        color: Color(0xFF4E2A1E),
                      ),
                    ),
                  ),
                ],
              ),
              content: SizedBox(
                width: 540,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: List.generate(totalPages, (idx) {
                        final active = idx == pageIndex;
                        return Container(
                          width: active ? 22 : 9,
                          height: 9,
                          margin: const EdgeInsets.symmetric(horizontal: 3),
                          decoration: BoxDecoration(
                            color: active
                                ? const Color(0xFFE65100)
                                : const Color(0xFFD7C29E),
                            borderRadius: BorderRadius.circular(5),
                          ),
                        );
                      }),
                    ),
                    const SizedBox(height: 14),
                    Flexible(
                      child: SingleChildScrollView(
                        child: buildPageContent(),
                      ),
                    ),
                  ],
                ),
              ),
              actions: [
                if (pageIndex > 0)
                  OutlinedButton.icon(
                    onPressed: () => setDialogState(() => pageIndex--),
                    style: OutlinedButton.styleFrom(
                      minimumSize: const Size(125, 48),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14),
                      ),
                    ),
                    icon: const Icon(Icons.arrow_back_rounded),
                    label: const Text(
                      'Previous',
                      style:
                          TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
                    ),
                  ),
                if (pageIndex < totalPages - 1)
                  FilledButton.icon(
                    onPressed: () => setDialogState(() => pageIndex++),
                    style: FilledButton.styleFrom(
                      backgroundColor: const Color(0xFF5D2A18),
                      foregroundColor: Colors.white,
                      minimumSize: const Size(140, 48),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14),
                      ),
                    ),
                    icon: const Icon(Icons.arrow_forward_rounded),
                    label: const Text(
                      'Next Step',
                      style:
                          TextStyle(fontSize: 15.5, fontWeight: FontWeight.bold),
                    ),
                  )
                else
                  FilledButton.icon(
                    onPressed: () => Navigator.of(ctx).pop(),
                    style: FilledButton.styleFrom(
                      backgroundColor: const Color(0xFFE65100),
                      foregroundColor: Colors.white,
                      minimumSize: const Size(200, 48),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14),
                      ),
                    ),
                    icon: const Icon(Icons.play_arrow_rounded, size: 24),
                    label: Text(
                      isFirstLaunch
                          ? 'Start Memory Walk!'
                          : 'Resume Garden Walk',
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
              ],
            );
          },
        );
      },
    );
    if (mounted) {
      setState(() {
        _isPaused = false;
        _lastTickElapsed = Duration.zero;
      });
    }
  }

  Widget _tutorialBadge({
    required IconData icon,
    required Color color,
    required String label,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withValues(alpha: 0.4)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 18, color: color),
          const SizedBox(width: 8),
          Text(
            label,
            style: TextStyle(
              fontSize: 13.5,
              fontWeight: FontWeight.bold,
              color: color,
            ),
          ),
        ],
      ),
    );
  }

  Widget _guideElementRow(
      CustomPainter painter, String title, String description) {
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0xFFE0CCA4)),
      ),
      child: Row(
        children: [
          SizedBox(width: 36, height: 36, child: CustomPaint(painter: painter)),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title,
                    style: const TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 14,
                        color: Color(0xFF3E2723))),
                Text(description,
                    style:
                        const TextStyle(fontSize: 13, color: Colors.black87)),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // =========================================================================
  // 15-Second Memory Note Overlay
  // =========================================================================
  void _openMemoryNote(_MemoryNoteInfo info) {
    _lanePressStarts.clear();
    for (final s in _heldKeysByCell.values) {
      s.clear();
    }
    _sensorInPress = false;
    _sensorPeakDepth = 0.0;
    _sensorPressDir = null;
    _activeMemoryNote = info;
    _memoryNoteRemainingSec = memoryNoteDurationSec;
  }

  void _dismissMemoryNote() {
    if (_activeMemoryNote == null) return;
    _activeMemoryNote = null;
    _memoryNoteRemainingSec = 0.0;
    _lastTickElapsed = Duration.zero;
    setState(() {});
  }

  Widget _buildMemoryNoteOverlay() {
    final note = _activeMemoryNote;
    if (note == null) return const SizedBox.shrink();

    final progress =
        (_memoryNoteRemainingSec / memoryNoteDurationSec).clamp(0.0, 1.0);
    final secsCeil = _memoryNoteRemainingSec.ceil().clamp(0, 15);

    return Positioned.fill(
      child: Container(
        color: Colors.black.withValues(alpha: 0.45),
        alignment: Alignment.center,
        padding: const EdgeInsets.all(14),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: SingleChildScrollView(
            child: Container(
              padding: const EdgeInsets.fromLTRB(18, 14, 18, 14),
              decoration: BoxDecoration(
                color: const Color(0xFFFFFBF2),
                borderRadius: BorderRadius.circular(22),
                border: Border.all(color: note.item.color, width: 3),
                boxShadow: const [
                  BoxShadow(
                    color: Colors.black38,
                    blurRadius: 16,
                    offset: Offset(0, 6),
                  ),
                ],
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 9, vertical: 3),
                        decoration: BoxDecoration(
                          color: note.item.color.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Text(
                          '${note.stageLabel} • +${note.pointsAwarded} pts',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.bold,
                            color: note.item.color,
                          ),
                        ),
                      ),
                      const Spacer(),
                      Text(
                        'Closes in ${secsCeil}s',
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: Colors.black54,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  SizedBox(
                    width: 54,
                    height: 54,
                    child: CustomPaint(
                      painter: _MiniObjectPainter(
                        type: _MapObjType.treat,
                        treatKind: note.item,
                      ),
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    note.item.name,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontSize: 19,
                      fontWeight: FontWeight.bold,
                      color: Color(0xFF3E2723),
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    note.item.category.label,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      color: note.item.color,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    note.item.description,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontSize: 13.5,
                      height: 1.35,
                      color: Colors.black87,
                    ),
                  ),
                  const SizedBox(height: 10),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(6),
                    child: LinearProgressIndicator(
                      value: progress,
                      minHeight: 6,
                      color: note.item.color,
                      backgroundColor: Colors.black12,
                    ),
                  ),
                  const SizedBox(height: 10),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton(
                      onPressed: _dismissMemoryNote,
                      style: FilledButton.styleFrom(
                        backgroundColor: note.item.color,
                        foregroundColor: Colors.white,
                        minimumSize: const Size.fromHeight(42),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14),
                        ),
                      ),
                      child: const Text(
                        'Continue Walking',
                        style: TextStyle(
                            fontSize: 15, fontWeight: FontWeight.bold),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  // =========================================================================
  // Game Lifecycle, Smooth Animation Tick & Full-Push-Focused Input Handling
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
    _doorsOpened = 0;
    _treatsCollected = 0;
    _clocksCollected = 0;
    _hazardsHit = 0;
    _hazardsHopped = 0;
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
      _isPaused = true;
      _feedbackText =
          '$_levelThemeName: Collect items to unlock each door and continue down memory lane!';
      _feedbackColor = kTeal;
    });
    if (!_ticker.isActive) _ticker.start();

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _phase == _GamePhase.playing) {
        _showInstructionsDialog(isFirstLaunch: true);
      }
    });
  }

  void _onTick(Duration elapsed) {
    if (_phase != _GamePhase.playing) return;
    if (_isPaused || _lastTickElapsed == Duration.zero) {
      _lastTickElapsed = elapsed;
      return;
    }
    final dt = (elapsed - _lastTickElapsed).inMilliseconds / 1000.0;
    _lastTickElapsed = elapsed;
    if (dt <= 0 || dt > 0.5) return;

    // While a 15-second memory note is displayed, count down the note timer
    // without draining the player's walk clock.
    if (_activeMemoryNote != null) {
      _memoryNoteRemainingSec -= dt;
      if (_memoryNoteRemainingSec <= 0.0) {
        _activeMemoryNote = null;
        _memoryNoteRemainingSec = 0.0;
      }
      setState(() {});
      return;
    }

    _elapsedSec += dt;
    _clockSec = (_clockSec - dt).clamp(0.0, maxClockSec);

    if (_moveProgress < 1.0) {
      _moveProgress = (_moveProgress + dt / _moveDuration).clamp(0.0, 1.0);
      final eased = Curves.easeOutCubic.transform(_moveProgress);
      _playerVisualX = _moveFromX + (_moveToX - _moveFromX) * eased;
      _playerVisualY = _moveFromY + (_moveToY - _moveFromY) * eased;
    } else {
      _playerVisualX = _playerX.toDouble();
      _playerVisualY = _playerY.toDouble();
    }

    final followAlpha = 1.0 - exp(-6.8 * dt);
    _cameraX += (_playerVisualX + 0.5 - _cameraX) * followAlpha;
    _cameraY += (_playerVisualY + 0.5 - _cameraY) * followAlpha;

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
    if (_phase != _GamePhase.playing || _isPaused || _activeMemoryNote != null) {
      return;
    }
    if (_lanePressStarts.containsKey(_tileCell)) return;
    _lanePressStarts[_tileCell] = _elapsedSec;
    setState(() {});
  }

  void _onInputUp(int cell) {
    if (_phase != _GamePhase.playing || _isPaused || _activeMemoryNote != null) {
      return;
    }
    final start = _lanePressStarts.remove(_tileCell);
    if (start == null) return;
    final dir = _effectiveSensorDir;
    final held = (_elapsedSec - start).clamp(0.0, 10.0);
    final res = _classifyHoldRatio(held, _targetHoldSec);
    _handleResolvedPress(res, dir: dir, source: 'Tile ${dir.label}');
  }

  void _handleResolvedPress(
    PressResult result, {
    required _MoveDir dir,
    required String source,
  }) {
    if (_phase != _GamePhase.playing || _isPaused || _activeMemoryNote != null) {
      return;
    }
    _selectedDir = dir;
    _stats.add(result);

    if (result == PressResult.none) {
      _combo = 0;
      setState(() {
        _feedbackText =
            '$source press was too quick — hold firmly until the FULL green bar fills!';
        _feedbackColor = kNoneColor;
      });
      return;
    }

    // Spawn the hint amulet after 5 full presses in the current stage
    if (result == PressResult.full &&
        _stageFullPresses >= amuletUnlockFullPresses &&
        !_amuletSpawnedThisLevel &&
        !_amuletCollectedThisLevel) {
      _spawnRewardAmuletNearPlayer();
    }

    final steps = result == PressResult.full ? 2 : 1;
    _movePlayerInDirection(
      dir,
      steps,
      isFull: result == PressResult.full,
      source: source,
    );
  }

  void _openCourtyardDoor(_CourtyardDoor door) {
    if (door.opened) return;
    door.opened = true;
    _doorsOpened++;
    _score += door.bonusPoints;
    _clockSec = (_clockSec + door.bonusSeconds).clamp(0.0, maxClockSec);

    final wx = door.x + 0.5;
    final wy = door.y + 0.3;
    _spawnPopup(
      wx,
      wy,
      'OPENED! +${door.bonusPoints} & +${door.bonusSeconds.round()}s',
      door.color,
    );
    _spawnBurst(wx, door.y + 0.5, const Color(0xFFFFD54F), count: 24);

    final nextPrompt = switch (door.stage) {
      1 => 'Now collect the next set of memories to unlock ${_doors[1].name}!',
      2 => 'Find the ${_requiredKeyColor.label} Key to unlock ${_doors[2].name}!',
      _ => 'The chapter path is open — step up to unlock the Treasure Chest!',
    };
    _feedbackText =
        '${door.name} Opened! Reward: ${door.rewardName} (+${door.bonusPoints} pts, +${door.bonusSeconds.round()}s). $nextPrompt';
    _feedbackColor = door.color;
  }

  void _movePlayerInDirection(
    _MoveDir dir,
    int steps, {
    required bool isFull,
    required String source,
  }) {
    final step1X = _playerX + dir.dx;
    final step1Y = _playerY + dir.dy;

    final door1 = _doorAt(step1X, step1Y);
    if (door1 != null && !door1.opened && !_isDoorReady(door1)) {
      _spawnPopup(step1X + 0.5, step1Y + 0.25, 'LOCKED GATE', door1.color);
      setState(() {
        _feedbackText = door1.stage <= 2
            ? '${door1.name} is locked! Collect ${_remainingForStage(door1.stage)} more item(s) first.'
            : '${door1.name} is locked! Find the ${_requiredKeyColor.label} Key first.';
        _feedbackColor = door1.color;
      });
      return;
    }

    if (!_isWalkableBase(step1X, step1Y)) {
      setState(() {
        _feedbackText =
            'Garden wall or koi pond ${dir.label} — choose an open walkway.';
        _feedbackColor = Colors.orange.shade800;
      });
      return;
    }

    final obj1 = _objectAt(step1X, step1Y);
    if (obj1 != null && obj1.type == _MapObjType.chest && !_hasMasterKey) {
      _spawnPopup(
          step1X + 0.5, step1Y + 0.2, 'NEED KEY', _requiredKeyColor.color);
      setState(() {
        _feedbackText =
            'Chest is locked! Collect the ${_requiredKeyColor.label} Key first.';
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
    final door2 = _doorAt(step2X, step2Y);
    final step2LockedDoor =
        door2 != null && !door2.opened && !_isDoorReady(door2);
    final obj2 =
        _isWalkableBase(step2X, step2Y) ? _objectAt(step2X, step2Y) : null;
    final step2LockedChest =
        obj2 != null && obj2.type == _MapObjType.chest && !_hasMasterKey;

    final step2HazardBrake = isFull && obj2 != null && obj2.isHazard;

    final canStep2 = steps == 2 &&
        _isWalkableBase(step2X, step2Y) &&
        !step2LockedDoor &&
        !step2LockedChest &&
        !step2HazardBrake;
    final actualSteps = canStep2 ? 2 : 1;

    bool specialEvent = false;
    bool hoppedHazard = false;

    if (door1 != null && !door1.opened && _isDoorReady(door1)) {
      _openCourtyardDoor(door1);
      specialEvent = true;
    }

    if (actualSteps == 2 && obj1 != null) {
      if (obj1.isHazard) {
        hoppedHazard = true;
        _hazardsHopped++;
        _score += 5;
        _spawnPopup(
            step1X + 0.5, step1Y + 0.25, 'HOP! +5', Colors.amber.shade800);
        _spawnBurst(step1X + 0.5, step1Y + 0.5, Colors.amber.shade700,
            count: 12);
      } else if (obj1.type == _MapObjType.chest && _hasMasterKey) {
        _playerX = step1X;
        _playerY = step1Y;
        _startPlayerGlide(isHop: false);
        _unlockChestAndAdvance();
        return;
      } else if (obj1.type == _MapObjType.clock ||
          obj1.type == _MapObjType.treat ||
          obj1.type == _MapObjType.key ||
          obj1.type == _MapObjType.amulet) {
        _interactWithObject(obj1);
        specialEvent = true;
      }
    }

    _playerX += dir.dx * actualSteps;
    _playerY += dir.dy * actualSteps;
    _startPlayerGlide(isHop: actualSteps == 2);

    final destDoor = _doorAt(_playerX, _playerY);
    if (destDoor != null && !destDoor.opened && _isDoorReady(destDoor)) {
      _openCourtyardDoor(destDoor);
      specialEvent = true;
    }

    final destObj = _objectAt(_playerX, _playerY);
    if (destObj != null) {
      if (destObj.type == _MapObjType.chest) {
        if (_hasMasterKey) {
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
            'Great FULL Push ${dir.label}! Kitty hopped cleanly over the firecracker (+5 pts)!';
        _feedbackColor = kFullColor;
      } else if (step2HazardBrake) {
        _feedbackText =
            'Safe stop before the firecracker! Do one more FULL Push ${dir.label} to hop right over it (+5 pts)!';
        _feedbackColor = kFullColor;
      } else if (!isFull) {
        _feedbackText =
            'Short step ${dir.label} (1 tile). Hold a little longer to the FULL green bar for a full stride!';
        _feedbackColor = kHalfColor;
      } else if (actualSteps == 1) {
        _feedbackText =
            'Strong FULL Push ${dir.label} → reached courtyard edge (Zone $_currentZone).';
        _feedbackColor = kFullColor;
      } else {
        _feedbackText =
            'Strong FULL Push ${dir.label} → smooth 2-tile stride (Zone $_currentZone).';
        _feedbackColor = kFullColor;
      }
    }

    _recomputeRoute();
    setState(() {});
  }

  void _interactWithObject(_MapObject obj) {
    final wx = obj.x + 0.5;
    final wy = obj.y + 0.3;

    switch (obj.type) {
      case _MapObjType.treat:
        obj.collected = true;
        _treatsCollected++;
        _score += 8;
        for (final t in _treatList) {
          if (!t.collected && t.kind == obj.treatKind && t.stage == obj.stage) {
            t.collected = true;
            break;
          }
        }
        final rem = _remainingForStage(obj.stage);
        final door = _doors[obj.stage - 1];
        final item = obj.treatKind ?? _MemoryItem.kopi;
        if (rem == 0) {
          _spawnPopup(wx, wy, 'GATE READY!', door.color);
          _spawnBurst(wx, obj.y + 0.5, const Color(0xFFFFD54F), count: 20);
          _feedbackText =
              'Collected ${item.name} (+8 pts)! ${door.name} is now UNLOCKED!';
          _feedbackColor = door.color;
        } else {
          _spawnPopup(wx, wy, '+8 FOUND!', item.color);
          _spawnBurst(wx, obj.y + 0.5, item.color, count: 14);
          _feedbackText =
              'Collected ${item.name} (+8 pts)! Find $rem more item to unlock ${door.name}.';
          _feedbackColor = const Color(0xFF2E7D32);
        }
        _openMemoryNote(_MemoryNoteInfo(
          item: item,
          stageLabel: 'Round $_level • ${item.category.label}',
          pointsAwarded: 8,
        ));
        break;

      case _MapObjType.amulet:
        obj.collected = true;
        _amuletCollectedThisLevel = true;
        _showHintPath = true;
        _score += 10;
        _spawnPopup(wx, wy, 'HINT ON! +10', const Color(0xFFD4A017));
        _spawnBurst(wx, obj.y + 0.5, const Color(0xFFFFD54F), count: 22);
        _feedbackText =
            'Hint Amulet collected (+10 pts)! The golden hint trail is now active to guide your way.';
        _feedbackColor = const Color(0xFF9A6700);
        break;

      case _MapObjType.key:
        obj.collected = true;
        _hasMasterKey = true;
        _score += 15;
        _spawnPopup(wx, wy, '+15 KEY!', _requiredKeyColor.color);
        _spawnBurst(wx, obj.y + 0.5, _requiredKeyColor.color, count: 20);
        _feedbackText =
            'Found the ${_requiredKeyColor.label} Key (+15 pts)! Head to ${_doors[2].name}!';
        _feedbackColor = _requiredKeyColor.color;
        break;

      case _MapObjType.clock:
        obj.collected = true;
        _clocksCollected++;
        _clockSec = (_clockSec + 15.0).clamp(0.0, maxClockSec);
        _score += 5;
        _spawnPopup(wx, wy, '+15s!', const Color(0xFF00897B));
        _spawnBurst(wx, obj.y + 0.5, const Color(0xFF00897B), count: 14);
        _feedbackText = 'Pocket Watch collected! +15 seconds & +5 pts!';
        _feedbackColor = const Color(0xFF00897B);
        break;

      case _MapObjType.firecracker:
        obj.collected = true;
        _hazardsHit++;
        _combo = 0;
        _score = max(0, _score - 5);
        _clockSec = max(0.0, _clockSec - 5.0);
        _spawnPopup(wx, wy, 'POP! -5', Colors.red.shade700);
        _spawnBurst(wx, obj.y + 0.5, Colors.deepOrange, count: 16);
        _feedbackText =
            'Stepped on a firecracker (-5 pts, -5s). Hold to FULL Push to hop cleanly over them!';
        _feedbackColor = Colors.red.shade700;
        break;

      case _MapObjType.chest:
      case _MapObjType.door:
        break;
    }
  }

  void _unlockChestAndAdvance() {
    _chestsOpened++;
    _levelsCleared++;
    final timeBonus = (_clockSec / 5.0).round();
    _score += 40 + timeBonus;

    if (_level >= maxLevels) {
      _finishGame(
        completedAll: true,
        reason:
            'All $maxLevels Singapore Memory Lane chapters completed! Grand bonus +${40 + timeBonus} pts!',
      );
      return;
    }

    _clockSec = (_clockSec + 25.0).clamp(0.0, maxClockSec);
    _setupLevel(_level + 1);
    setState(() {
      _feedbackText =
          'Chapter Unlocked (+${40 + timeBonus} pts, +25s)! Welcome to $_levelThemeName.';
      _feedbackColor = kGreen;
    });
  }

  String _nextStepHint() {
    if (!_showHintPath) {
      if (_amuletSpawnedThisLevel && !_amuletCollectedThisLevel) {
        return 'Hint trail is off — collect the golden Hint Amulet near your cat to turn it on!';
      }
      final leftForAmulet =
          max(0, amuletUnlockFullPresses - _stageFullPresses);
      return leftForAmulet > 0
          ? 'Hint trail is off ($leftForAmulet full push(es) this stage until Hint Amulet appears).'
          : 'Hint trail is off.';
    }

    final checkDir = _effectiveSensorDir;
    final s1x = _playerX + checkDir.dx;
    final s1y = _playerY + checkDir.dy;
    final s2x = _playerX + checkDir.dx * 2;
    final s2y = _playerY + checkDir.dy * 2;

    if (_isWalkableBase(s1x, s1y)) {
      final obj1 = _objectAt(s1x, s1y);
      if (obj1 != null && obj1.isHazard && _isWalkable(s2x, s2y)) {
        return 'Firecracker right ahead (${checkDir.label}) — FULL Push ${checkDir.label} to hop cleanly over it (+5 pts)!';
      }
    }

    String goalText;
    if (!_doors[0].opened) {
      final rem = _remainingForStage(1);
      goalText = rem > 0
          ? 'Step 1: Collect $rem more item(s) to unlock ${_doors[0].name}.'
          : 'Step 1 Ready: Walk through ${_doors[0].name}!';
    } else if (!_doors[1].opened) {
      final rem = _remainingForStage(2);
      goalText = rem > 0
          ? 'Step 2: Collect $rem more item(s) to unlock ${_doors[1].name}.'
          : 'Step 2 Ready: Walk through ${_doors[1].name}!';
    } else if (!_doors[2].opened) {
      goalText = !_hasMasterKey
          ? 'Step 3: Find the ${_requiredKeyColor.label} Key to unlock ${_doors[2].name}.'
          : 'Step 3 Ready: Walk through ${_doors[2].name} to continue!';
    } else {
      goalText =
          'Final Step: Walk into the Treasure Chest to complete this chapter!';
    }

    final hintText =
        _hintDir != null ? ' Suggested direction: ${_hintDir!.label}.' : '';
    return '$goalText$hintText';
  }

  (String?, Color) _directionBadge(_MoveDir dir) {
    final s1x = _playerX + dir.dx;
    final s1y = _playerY + dir.dy;
    final s2x = _playerX + dir.dx * 2;
    final s2y = _playerY + dir.dy * 2;

    final door1 = _doorAt(s1x, s1y);
    if (door1 != null && !door1.opened) {
      return _isDoorReady(door1)
          ? ('OPEN GATE!', door1.color)
          : ('Locked', Colors.grey.shade700);
    }

    if (!_isWalkableBase(s1x, s1y)) {
      return ('Blocked', Colors.grey.shade600);
    }

    final obj1 = _objectAt(s1x, s1y);
    if (obj1 != null) {
      if (obj1.type == _MapObjType.chest) {
        return _hasMasterKey
            ? ('UNLOCK!', const Color(0xFFD4A017))
            : ('Locked', _requiredKeyColor.color);
      }
      if (obj1.isHazard) {
        return _isWalkable(s2x, s2y)
            ? ('HOP! +5', Colors.deepOrange)
            : ('Cracker', Colors.red.shade700);
      }
      if (obj1.type == _MapObjType.key) return ('KEY!', _requiredKeyColor.color);
      if (obj1.type == _MapObjType.clock) return ('+15s!', kTeal);
      if (obj1.type == _MapObjType.amulet) {
        return ('HINT!', const Color(0xFFD4A017));
      }
      if (obj1.type == _MapObjType.treat) return ('FOUND!', kFullColor);
    }

    if (_isWalkableBase(s2x, s2y)) {
      final door2 = _doorAt(s2x, s2y);
      if (door2 != null && !door2.opened && _isDoorReady(door2)) {
        return ('GATE!', door2.color);
      }
      final obj2 = _objectAt(s2x, s2y);
      if (obj2 != null) {
        if (obj2.type == _MapObjType.chest && _hasMasterKey) {
          return ('CHEST!', const Color(0xFFD4A017));
        }
        if (obj2.type == _MapObjType.key) return ('KEY!', _requiredKeyColor.color);
        if (obj2.type == _MapObjType.clock) return ('+15s', kTeal);
        if (obj2.type == _MapObjType.amulet) {
          return ('HINT', const Color(0xFFD4A017));
        }
        if (obj2.type == _MapObjType.treat) return ('FOUND', kFullColor);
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
          BoxShadow(color: Colors.black12, blurRadius: 8, offset: Offset(0, 3)),
        ],
      ),
      child: ListView(
        padding: const EdgeInsets.all(12),
        children: [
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
                      Text('ROUND $_level / $maxLevels',
                          style: const TextStyle(
                              fontSize: 12.5,
                              letterSpacing: 0.7,
                              fontWeight: FontWeight.w800,
                              color: Color(0xFFFFE082))),
                      Text(_levelThemeName,
                          style: const TextStyle(
                              fontSize: 11.5, color: Color(0xFFFFE0B2))),
                      const SizedBox(height: 2),
                      Text('$_score pts',
                          style: const TextStyle(
                              fontSize: 20,
                              fontWeight: FontWeight.bold,
                              color: Colors.white)),
                      Text('Doors $_doorsOpened • Combo x$_combo',
                          style: const TextStyle(
                              fontSize: 11, color: Color(0xFFFFD8A8))),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),

          const Text('Memory Lane Steps',
              style: TextStyle(
                  fontWeight: FontWeight.bold,
                  fontSize: 14,
                  color: Color(0xFF5D2A18))),
          const SizedBox(height: 6),

          _buildDoorStageCard(
            stepNum: 1,
            door: _doors[0],
            tasks: _treatList.where((t) => t.stage == 1).toList(),
            isActive: !_doors[0].opened,
          ),
          _buildDoorStageCard(
            stepNum: 2,
            door: _doors[1],
            tasks: _treatList.where((t) => t.stage == 2).toList(),
            isActive: _doors[0].opened && !_doors[1].opened,
          ),
          _buildKeyVaultCard(
            door: _doors[2],
            isActive: _doors[1].opened && !_doors[2].opened,
          ),
          _buildFinalChestCard(isActive: _doors[2].opened),

          const Divider(height: 16, color: Color(0xFFC5A879)),

          const Text('Park Courtyards (3×3)',
              style: TextStyle(
                  fontWeight: FontWeight.bold,
                  fontSize: 12.5,
                  color: Color(0xFF5D2A18))),
          const SizedBox(height: 6),
          _buildZoneMiniGrid(),
        ],
      ),
    );
  }

  Widget _buildDoorStageCard({
    required int stepNum,
    required _CourtyardDoor door,
    required List<_TreatTask> tasks,
    required bool isActive,
  }) {
    final ready = _isDoorReady(door);
    return Container(
      margin: const EdgeInsets.only(bottom: 7),
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: door.opened
            ? const Color(0xFFE8F5E9).withValues(alpha: 0.7)
            : (isActive ? const Color(0xFFFFFBF0) : const Color(0xFFEFE5CD)),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: door.opened
              ? Colors.green.shade400
              : (isActive ? door.color : const Color(0xFFCBB68E)),
          width: isActive ? 2.0 : 1.1,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              SizedBox(
                width: 22,
                height: 22,
                child: CustomPaint(
                  painter: _MiniObjectPainter(
                    type: _MapObjType.door,
                    doorColor: door.color,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  'Door $stepNum: ${door.name}',
                  style: TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 12.5,
                    color: door.opened ? kFullColor : const Color(0xFF3E2723),
                  ),
                ),
              ),
              Icon(
                door.opened
                    ? Icons.check_circle_rounded
                    : (ready ? Icons.lock_open_rounded : Icons.lock_outline),
                size: 18,
                color: door.opened
                    ? kFullColor
                    : (ready ? door.color : Colors.black38),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            door.opened
                ? 'Reward claimed: ${door.rewardName} (+${door.bonusPoints} pts)'
                : (ready
                    ? 'UNLOCKED! Walk through for ${door.rewardName} (+${door.bonusPoints} pts, +${door.bonusSeconds.round()}s)'
                    : 'Collect items below → unlocks ${door.name}'),
            style: TextStyle(
              fontSize: 11,
              fontWeight:
                  ready && !door.opened ? FontWeight.bold : FontWeight.normal,
              color: ready && !door.opened ? door.color : Colors.black87,
            ),
          ),
          if (!door.opened) ...[
            const SizedBox(height: 5),
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: [
                for (final t in tasks)
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                    decoration: BoxDecoration(
                      color: t.collected
                          ? const Color(0xFFE8F5E9)
                          : Colors.white,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: t.collected
                            ? Colors.green.shade400
                            : const Color(0xFFDCC79E),
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        SizedBox(
                          width: 18,
                          height: 18,
                          child: CustomPaint(
                            painter: _MiniObjectPainter(
                              type: _MapObjType.treat,
                              treatKind: t.kind,
                            ),
                          ),
                        ),
                        const SizedBox(width: 4),
                        Text(
                          t.kind.name,
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            decoration: t.collected
                                ? TextDecoration.lineThrough
                                : null,
                            color: t.collected
                                ? Colors.black45
                                : const Color(0xFF3E2723),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildKeyVaultCard({
    required _CourtyardDoor door,
    required bool isActive,
  }) {
    return Container(
      margin: const EdgeInsets.only(bottom: 7),
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: door.opened
            ? const Color(0xFFE8F5E9).withValues(alpha: 0.7)
            : (isActive ? const Color(0xFFFFFBF0) : const Color(0xFFEFE5CD)),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: door.opened
              ? Colors.green.shade400
              : (isActive ? door.color : const Color(0xFFCBB68E)),
          width: isActive ? 2.0 : 1.1,
        ),
      ),
      child: Row(
        children: [
          SizedBox(
            width: 24,
            height: 24,
            child: CustomPaint(
              painter: _MiniObjectPainter(
                type: _MapObjType.key,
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
                  'Door 3: ${door.name}',
                  style: TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 12.5,
                    color: door.opened ? kFullColor : const Color(0xFF3E2723),
                  ),
                ),
                Text(
                  door.opened
                      ? 'Opened: ${door.rewardName} (+${door.bonusPoints} pts)'
                      : (_hasMasterKey
                          ? 'Key Found! Open gate to unlock next chapter (+${door.bonusPoints} pts)'
                          : 'Find ${_requiredKeyColor.label} Key to open'),
                  style: const TextStyle(fontSize: 11, color: Colors.black87),
                ),
              ],
            ),
          ),
          Icon(
            door.opened
                ? Icons.check_circle_rounded
                : (_hasMasterKey ? Icons.lock_open_rounded : Icons.lock_outline),
            size: 18,
            color: door.opened
                ? kFullColor
                : (_hasMasterKey ? door.color : Colors.black38),
          ),
        ],
      ),
    );
  }

  Widget _buildFinalChestCard({required bool isActive}) {
    return Container(
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: isActive ? const Color(0xFFFFF4DC) : const Color(0xFFEFE5CD),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: isActive ? const Color(0xFFD4A017) : const Color(0xFFCBB68E),
          width: isActive ? 2.2 : 1.1,
        ),
      ),
      child: Row(
        children: [
          SizedBox(
            width: 28,
            height: 28,
            child: CustomPaint(
              painter: _MiniObjectPainter(
                type: _MapObjType.chest,
                keyColor: _requiredKeyColor,
              ),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Chapter Chest',
                  style: TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 12.5,
                    color: Color(0xFF5D2A18),
                  ),
                ),
                Text(
                  isActive
                      ? 'Open chest to advance to the next chapter!'
                      : 'Waiting in Zone 9 past Door 3',
                  style: const TextStyle(fontSize: 11, color: Colors.black87),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildZoneMiniGrid() {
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
        final isChestZone = zoneNum == 9;
        final hasKey = !_hasMasterKey &&
            _objects.any((o) =>
                !o.collected && o.zone == zoneNum && o.type == _MapObjType.key);
        final treatsInZone = _objects
            .where((o) =>
                !o.collected && o.zone == zoneNum && o.type == _MapObjType.treat)
            .length;

        final marker = isChestZone
            ? '★'
            : (hasKey ? 'K' : (treatsInZone > 0 ? '•$treatsInZone' : ''));

        return Container(
          decoration: BoxDecoration(
            color: isPlayerHere
                ? const Color(0xFFFFD54F)
                : (hasKey
                    ? _requiredKeyColor.tint.withValues(alpha: 0.75)
                    : (treatsInZone > 0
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
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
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
                        fontSize: 14)),
                const SizedBox(height: 2),
                Text(_nextStepHint(),
                    style:
                        const TextStyle(fontSize: 12.5, color: Colors.black87)),
              ],
            ),
          ),
          const SizedBox(height: 8),
          Expanded(
            child: Stack(
              children: [
                Container(
                  width: double.infinity,
                  height: double.infinity,
                  decoration: BoxDecoration(
                    color: const Color(0xFF2B4B2F),
                    borderRadius: BorderRadius.circular(18),
                    border:
                        Border.all(color: const Color(0xFF5D2A18), width: 4),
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
                    painter: _HeritageParkPainter(
                      grid: _grid,
                      doors: _doors,
                      isDoorReady: _isDoorReady,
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
                      hasMasterKey: _hasMasterKey,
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
                _buildMemoryNoteOverlay(),
              ],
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
                          'Aim → ${sensorTargetDir.label}',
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
                    label: const Text('Auto-Aim',
                        style: TextStyle(fontSize: 12)),
                    selected: _autoAimSensor,
                    selectedColor: const Color(0xFFFFE0B2),
                    visualDensity: VisualDensity.compact,
                    onSelected: (v) => setState(() => _autoAimSensor = v),
                  ),
                  FilterChip(
                    avatar: Icon(
                      _showHintPath
                          ? Icons.auto_awesome_rounded
                          : Icons.lock_outline_rounded,
                      size: 14,
                      color: _amuletCollectedThisLevel
                          ? const Color(0xFF8D5524)
                          : Colors.grey,
                    ),
                    label: Text(
                      _showHintPath
                          ? 'Hint Trail (Active)'
                          : 'Hint Trail (Amulet @ $amuletUnlockFullPresses Full)',
                      style: TextStyle(
                        fontSize: 12,
                        color: _amuletCollectedThisLevel
                            ? Colors.black87
                            : Colors.grey.shade600,
                      ),
                    ),
                    selected: _showHintPath,
                    selectedColor: const Color(0xFFFFE082),
                    backgroundColor: _amuletCollectedThisLevel
                        ? null
                        : Colors.grey.shade200,
                    disabledColor: Colors.grey.shade200,
                    visualDensity: VisualDensity.compact,
                    onSelected: _amuletCollectedThisLevel
                        ? (v) => setState(() => _showHintPath = v)
                        : null,
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              _buildAimPad(),
              const SizedBox(width: 10),
              Expanded(child: _buildPushTile()),
            ],
          ),
          const SizedBox(height: 5),
          Text(
            'Pick a direction with the arrows, then hold the tile (or Space / Enter) firmly to the FULL green bar (${_targetHoldSec.toStringAsFixed(1)}s) for a full stride & firecracker hop!',
            style: const TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                color: Color(0xFF4E2A1E)),
            textAlign: TextAlign.center,
          ),
        ],
      ),
    );
  }

  // Arrow buttons only AIM the cat. The single tile does the moving.
  Widget _buildAimPad() {
    return SizedBox(
      width: 160,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          _buildAimButton(_MoveDir.up),
          const SizedBox(height: 4),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              _buildAimButton(_MoveDir.left),
              const SizedBox(width: 4),
              _buildAimButton(_MoveDir.down),
              const SizedBox(width: 4),
              _buildAimButton(_MoveDir.right),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildAimButton(_MoveDir dir) {
    final selected = _effectiveSensorDir == dir;
    return Semantics(
      button: true,
      label: 'Aim ${dir.label}',
      child: GestureDetector(
        onTap: () => setState(() {
          _selectedDir = dir;
          _autoAimSensor = false;
        }),
        child: Container(
          width: 50,
          height: 44,
          decoration: BoxDecoration(
            color: selected ? const Color(0xFFFFE0B2) : const Color(0xFFF9F3E6),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: selected
                  ? const Color(0xFFE65100)
                  : const Color(0xFFCBB68E),
              width: selected ? 2.2 : 1.3,
            ),
          ),
          child: Icon(dir.icon, size: 26, color: const Color(0xFF3E2723)),
        ),
      ),
    );
  }

  Widget _buildPushTile() {
    final aimDir = _sensorInPress
        ? (_sensorPressDir ?? _effectiveSensorDir)
        : _effectiveSensorDir;
    final start = _lanePressStarts[_tileCell];
    final held = start != null
        ? (_elapsedSec - start).clamp(0.0, _targetHoldSec * 1.2).toDouble()
        : 0.0;
    final sensorDriving = _sensorInPress;
    final fillRatio = sensorDriving
        ? _sensorDepth.clamp(0.0, 1.0).toDouble()
        : (held / _targetHoldSec).clamp(0.0, 1.0).toDouble();
    final reachedFull = sensorDriving
        ? _sensorDepth >= 0.85
        : _classifyHoldRatio(held, _targetHoldSec) == PressResult.full;

    final isHolding = start != null || sensorDriving;
    final (badgeText, badgeColor) = _directionBadge(aimDir);
    final isBlocked = badgeText == 'Blocked' || badgeText == 'Locked';

    final Color barColor = isHolding
        ? (reachedFull ? kFullColor : Colors.amber.shade700)
        : const Color(0xFFE65100);

    return Listener(
      onPointerDown: (_) => _input.press(_tileCell),
      onPointerUp: (_) => _input.release(_tileCell),
      onPointerCancel: (_) => _input.release(_tileCell),
      child: Container(
        height: 96,
        decoration: BoxDecoration(
          color: isHolding
              ? barColor.withValues(alpha: 0.14)
              : const Color(0xFFFFF4DC),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: barColor, width: 2.4),
        ),
        padding: const EdgeInsets.fromLTRB(10, 6, 10, 6),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Row(
              children: [
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                  decoration: BoxDecoration(
                    color: const Color(0xFF4E2A1E),
                    borderRadius: BorderRadius.circular(5),
                  ),
                  child: const Text(
                    'TILE',
                    style: TextStyle(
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
                  child: const Text(
                    'Space / Enter / 1',
                    style: TextStyle(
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
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  aimDir.icon,
                  size: 24,
                  color: isBlocked ? Colors.grey : const Color(0xFF3E2723),
                ),
                const SizedBox(width: 6),
                Text(
                  isHolding
                      ? (reachedFull ? 'FULL!' : 'HOLD...')
                      : 'PUSH ${aimDir.label}',
                  style: TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w900,
                    color: isHolding
                        ? barColor
                        : (isBlocked
                            ? Colors.grey
                            : const Color(0xFF3E2723)),
                  ),
                ),
                if (!isHolding) ...[
                  const SizedBox(width: 4),
                  const Icon(Icons.sensors, size: 15, color: Color(0xFFE65100)),
                ],
              ],
            ),
            SizedBox(
              height: 12,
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
                        left: box.maxWidth * 0.90,
                        top: 0,
                        bottom: 0,
                        child: Container(width: 2.5, color: Colors.white),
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
                              ? 'Singapore Memory Lane Complete!'
                              : 'Memory Walk Complete',
                          style: const TextStyle(
                            fontSize: 22,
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
                    const Text('Memory Walk Summary',
                        style: TextStyle(
                            fontSize: 17, fontWeight: FontWeight.bold)),
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 12,
                      runSpacing: 10,
                      children: [
                        _statPill('Score', '$_score pts', Colors.amber.shade800),
                        _statPill('Chapters Done', '$_chestsOpened / $maxLevels',
                            const Color(0xFF6D4C41)),
                        _statPill('Doors Opened', '$_doorsOpened',
                            const Color(0xFF2E7D32)),
                        _statPill(
                            'Memories Found', '$_treatsCollected', kFullColor),
                        _statPill('Crackers Hopped', '$_hazardsHopped',
                            Colors.deepOrange),
                        _statPill('Watches (+15s)', '$_clocksCollected', kTeal),
                        _statPill('Best Full Combo', 'x$_bestCombo',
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
    final goodEvents = _chestsOpened +
        _doorsOpened +
        _treatsCollected +
        _clocksCollected +
        _hazardsHopped;
    final totalEvents = max(1, goodEvents + _hazardsHit);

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
        id: 'thv2-1tile-${DateTime.now().millisecondsSinceEpoch}',
        activity: 'Singapore Memory Lane Walk (USB Serial Port)',
        date: DateTime.now(),
        difficulty: '${_mrcLevel.label} • Round $_level',
        durationSeconds: max(1, _elapsedSec.round()),
        correctAttempts: goodEvents,
        incorrectAttempts: _hazardsHit + _stats.none,
        fullPresses: _stats.full,
        halfPresses: _stats.half,
        noPresses: _stats.none,
        completed: completedAll,
        notes:
            'USB Serial 1-Tile • Score $_score • Doors $_doorsOpened • Chapters $_chestsOpened • Memories $_treatsCollected • Hopped $_hazardsHopped • Next: ${_lastMlResult!.recommendedMrcLevel.label}',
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
          'Singapore Memory Lane Walk (1 Tile)',
          style: TextStyle(fontWeight: FontWeight.bold),
        ),
        actions: [
          if (_phase == _GamePhase.playing) ...[
            TextButton.icon(
              onPressed: () => _showInstructionsDialog(isFirstLaunch: false),
              icon: const Icon(Icons.help_outline_rounded,
                  color: Color(0xFFFFE082)),
              label: const Text('How to Play',
                  style: TextStyle(color: Color(0xFFFFE082))),
            ),
            TextButton.icon(
              onPressed: () => _finishGame(
                  completedAll: false, reason: 'Session ended early.'),
              icon: const Icon(Icons.stop_circle_outlined,
                  color: Color(0xFFFFE082)),
              label: const Text('Finish',
                  style: TextStyle(color: Color(0xFFFFE082))),
            ),
          ],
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

  String get _bridgeStatusText {
    if (!_bridgeReachable) {
      return 'Bridge offline - run pushpoint_bridge.py (127.0.0.1:5000)';
    }
    if (!_deviceConnected) {
      return _deviceError.isEmpty
          ? 'Bridge online - ESP32 not connected'
          : 'Bridge online - ESP32 not connected ($_deviceError)';
    }
    if (_sensorsStale) {
      return 'ESP32 on $_devicePort - no recent sensor data';
    }
    if (_hallDepth == null && _fsrDepth == null) {
      return 'ESP32 on $_devicePort - zeroing sensors...';
    }
    return 'ESP32 connected on $_devicePort';
  }

  String _ago(DateTime? t) {
    if (t == null) return 'no tap yet';
    final s = DateTime.now().difference(t).inSeconds;
    return s < 1 ? 'just now' : '${s}s ago';
  }

  Widget _sensorChip({
    required IconData icon,
    required String title,
    required String sub,
    required String value,
    required Color accent,
    double? ratio,
  }) {
    return Container(
      width: 215,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: accent.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: accent.withValues(alpha: 0.45)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 15, color: accent),
              const SizedBox(width: 5),
              Text(title,
                  style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w800,
                      color: accent)),
              const SizedBox(width: 8),
              Flexible(
                child: Text(sub,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style:
                        const TextStyle(fontSize: 10.5, color: Colors.black54)),
              ),
            ],
          ),
          const SizedBox(height: 2),
          Text(value,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.bold,
                  color: Color(0xFF3E2723))),
          if (ratio != null) ...[
            const SizedBox(height: 4),
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(
                value: ratio.clamp(0.0, 1.0),
                minHeight: 6,
                color: accent,
                backgroundColor: Colors.black12,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _serialPortBanner() {
    final reachable = _bridgeReachable;
    final live = reachable && _deviceConnected && !_sensorsStale;
    final statusColor = live
        ? kFullColor
        : (reachable ? Colors.orange.shade800 : Colors.red.shade700);
    final usingFallback = live && (!_hallCal || !_fsrCal);
    String pct(double? d) => d == null ? '--' : '${(d * 100).round()}%';

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: const Color(0xFFFFFBF2),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0xFFD7C29E)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 10,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.usb_rounded, size: 18, color: statusColor),
                  const SizedBox(width: 6),
                  Text(_bridgeStatusText,
                      style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: statusColor)),
                ],
              ),
              if (live)
                Text(
                  'Depth ${(_sensorDepth * 100).round()}% ($_sensorState) '
                  '• Route: $_lastSensorRouteLabel',
                  style: const TextStyle(fontSize: 12, color: Colors.black87),
                ),
              if (usingFallback)
                TextButton(
                  onPressed: () => setState(_resetCalibration),
                  child: const Text('Re-zero'),
                ),
            ],
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              _sensorChip(
                icon: Icons.straighten_rounded,
                title: 'HALL',
                sub: _hallCal ? 'calibrated' : 'auto-zero',
                accent: const Color(0xFF1565C0),
                value: _hallRaw == null
                    ? 'no data'
                    : 'raw $_hallRaw • ${pct(_hallDepth)}',
                ratio: _hallDepth,
              ),
              _sensorChip(
                icon: Icons.touch_app_rounded,
                title: 'FSR',
                sub: _fsrCal ? 'calibrated' : 'auto-zero',
                accent: const Color(0xFFE65100),
                value: _fsrRaw == null
                    ? 'no data'
                    : 'raw $_fsrRaw • ${_fsrPressed ? 'PRESSED' : 'released'}',
                ratio: _fsrDepth,
              ),
              _sensorChip(
                icon: Icons.nfc_rounded,
                title: 'NFC',
                sub: 'taps $_nfcTapCount • ${_ago(_lastNfcTapAt)}',
                accent: const Color(0xFF6A1B9A),
                value: _nfcUid == 'None' ? 'No tag yet' : _nfcUid,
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
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Expanded(
                        child: Text(
                          'Singapore Memory Lane Walk',
                          style: TextStyle(
                              fontSize: 23,
                              fontWeight: FontWeight.bold,
                              color: Color(0xFFFFE082)),
                        ),
                      ),
                      SizedBox(
                        width: 54,
                        height: 54,
                        child: CustomPaint(
                          painter: _MiniCharacterPainter(
                            facing: _MoveDir.right,
                            animTime: 0.3,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  const Text(
                    'Stroll down memory lane with a chubby cat across 3 Singapore rounds:\n'
                    '• Round 1: Market treats & cultural holidays (CNY, Deepavali, Hari Raya, Mid-Autumn) + next-chapter gate.\n'
                    '• Round 2: Singapore flora & fauna (orchids, frangipani, otters, hornbills, crocodiles & more).\n'
                    '• Round 3: Singapore landmarks (Kampong Glam, Gardens by the Bay, Flyer, Cable Car & Nature Reserves).',
                    style: TextStyle(
                        color: Colors.white, fontSize: 14, height: 1.45),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),
            _serialPortBanner(),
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
              label: const Text('Start Memory Lane Walk',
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
              child: _serialPortBanner(),
            ),
            Expanded(
              child: wide
                  ? Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        SizedBox(width: 305, child: sidebar),
                        Expanded(child: boardArea),
                      ],
                    )
                  : Column(
                      children: [
                        SizedBox(height: 175, child: sidebar),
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
// Shared Illustrated Graphics Helpers (Map + Sidebar + Guide 1:1 Match)
// ===========================================================================
void _drawRewardAmulet(
  Canvas canvas,
  Rect rect, {
  double animTime = 0.0,
}) {
  final cx = rect.center.dx;
  final cy = rect.center.dy + rect.height * 0.04;
  final s = rect.width;

  final pulse = 0.44 + 0.06 * sin(animTime * 5.5);
  canvas.drawCircle(
    rect.center,
    s * pulse,
    Paint()
      ..shader = RadialGradient(
        colors: [
          const Color(0xFFFFD54F).withValues(alpha: 0.72),
          const Color(0xFFFFD54F).withValues(alpha: 0.0),
        ],
      ).createShader(Rect.fromCircle(center: rect.center, radius: s * pulse)),
  );

  // Red silk cord loop at top
  canvas.drawArc(
    Rect.fromCenter(
      center: Offset(cx, cy - s * 0.24),
      width: s * 0.24,
      height: s * 0.22,
    ),
    pi,
    pi,
    false,
    Paint()
      ..color = const Color(0xFFD32F2F)
      ..style = PaintingStyle.stroke
      ..strokeWidth = max(1.6, s * 0.055)
      ..strokeCap = StrokeCap.round,
  );

  // Golden medallion charm
  final r = s * 0.25;
  canvas.drawCircle(
    Offset(cx, cy + s * 0.04),
    r,
    Paint()
      ..shader = const RadialGradient(
        colors: [Color(0xFFFFF176), Color(0xFFD4920B)],
      ).createShader(
          Rect.fromCircle(center: Offset(cx, cy + s * 0.04), radius: r)),
  );
  canvas.drawCircle(
    Offset(cx, cy + s * 0.04),
    r,
    Paint()
      ..color = const Color(0xFF7B1616)
      ..style = PaintingStyle.stroke
      ..strokeWidth = max(1.3, s * 0.045),
  );

  // Inner star/sparkle emblem
  canvas.drawCircle(
    Offset(cx, cy + s * 0.04),
    r * 0.36,
    Paint()..color = const Color(0xFFD32F2F),
  );
}

void _drawHeritageDoor(
  Canvas canvas,
  Rect rect,
  Color gateColor, {
  bool readyToOpen = false,
  bool opened = false,
  double animTime = 0.0,
}) {
  final cx = rect.center.dx;
  final cy = rect.center.dy;
  final w = rect.width * 0.84;
  final h = rect.height * 0.84;

  if (opened) {
    final pillar = Paint()..color = gateColor.withValues(alpha: 0.85);
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(rect.left + rect.width * 0.04,
            rect.top + rect.height * 0.08, rect.width * 0.14, rect.height * 0.84),
        Radius.circular(rect.width * 0.05),
      ),
      pillar,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(rect.right - rect.width * 0.18,
            rect.top + rect.height * 0.08, rect.width * 0.14, rect.height * 0.84),
        Radius.circular(rect.width * 0.05),
      ),
      pillar,
    );
    return;
  }

  if (readyToOpen) {
    final pulse = 0.46 + 0.06 * sin(animTime * 5.2);
    canvas.drawCircle(
      rect.center,
      rect.width * pulse,
      Paint()
        ..shader = RadialGradient(
          colors: [
            const Color(0xFFFFE082).withValues(alpha: 0.72),
            const Color(0xFFFFE082).withValues(alpha: 0.0),
          ],
        ).createShader(
            Rect.fromCircle(center: rect.center, radius: rect.width * pulse)),
    );
  }

  final doorRect = RRect.fromRectAndCorners(
    Rect.fromCenter(
        center: Offset(cx, cy + h * 0.04), width: w, height: h * 0.84),
    topLeft: Radius.circular(w * 0.36),
    topRight: Radius.circular(w * 0.36),
    bottomLeft: Radius.circular(w * 0.06),
    bottomRight: Radius.circular(w * 0.06),
  );
  canvas.drawRRect(
    doorRect,
    Paint()
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [
          Color.lerp(gateColor, Colors.white, 0.15)!,
          Color.lerp(gateColor, Colors.black, 0.28)!,
        ],
      ).createShader(doorRect.outerRect),
  );
  canvas.drawRRect(
    doorRect,
    Paint()
      ..color = const Color(0xFFFFD54F)
      ..style = PaintingStyle.stroke
      ..strokeWidth = max(1.4, w * 0.06),
  );

  canvas.drawLine(
    Offset(cx, doorRect.top + h * 0.08),
    Offset(cx, doorRect.bottom),
    Paint()
      ..color = Colors.black38
      ..strokeWidth = max(1.0, w * 0.03),
  );
  final knockerPaint = Paint()..color = const Color(0xFFFFD54F);
  canvas.drawCircle(
      Offset(cx - w * 0.16, cy + h * 0.06), w * 0.075, knockerPaint);
  canvas.drawCircle(
      Offset(cx + w * 0.16, cy + h * 0.06), w * 0.075, knockerPaint);

  final badgeCenter = Offset(cx, cy - h * 0.20);
  canvas.drawCircle(
    badgeCenter,
    w * 0.16,
    Paint()..color = readyToOpen ? const Color(0xFFFFD54F) : Colors.black54,
  );
  canvas.drawCircle(
    badgeCenter,
    w * 0.07,
    Paint()..color = readyToOpen ? const Color(0xFF1B5E20) : Colors.white,
  );
}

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

  canvas.drawOval(
    Rect.fromCenter(
        center: Offset(cx, cy + h * 0.46), width: w * 1.02, height: h * 0.28),
    Paint()..color = Colors.black.withValues(alpha: 0.25),
  );

  final bodyRect = RRect.fromRectAndRadius(
    Rect.fromCenter(
        center: Offset(cx, cy + h * 0.12), width: w, height: h * 0.65),
    Radius.circular(w * 0.12),
  );
  canvas.drawRRect(
    bodyRect,
    Paint()
      ..shader = const LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [Color(0xFFA05F2C), Color(0xFF6D3B16)],
      ).createShader(bodyRect.outerRect),
  );

  final lidRect = RRect.fromRectAndRadius(
    Rect.fromCenter(
        center: Offset(cx, cy - h * 0.20), width: w * 1.04, height: h * 0.40),
    Radius.circular(w * 0.16),
  );
  canvas.drawRRect(
    lidRect,
    Paint()
      ..shader = const LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [Color(0xFFC27A3E), Color(0xFF8D5524)],
      ).createShader(lidRect.outerRect),
  );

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

  final lockRadius = w * 0.23;
  canvas.drawCircle(
      Offset(cx, cy + h * 0.04), lockRadius, Paint()..color = lockColor.color);
  canvas.drawCircle(
    Offset(cx, cy + h * 0.04),
    lockRadius,
    Paint()
      ..color = Colors.white
      ..style = PaintingStyle.stroke
      ..strokeWidth = max(1.2, w * 0.05),
  );
  canvas.drawCircle(Offset(cx, cy + h * 0.02), lockRadius * 0.28,
      Paint()..color = Colors.white);
  canvas.drawRect(
    Rect.fromCenter(
        center: Offset(cx, cy + h * 0.09),
        width: lockRadius * 0.24,
        height: lockRadius * 0.42),
    Paint()..color = Colors.white,
  );
}

void _drawColoredKey(
  Canvas canvas,
  Rect rect,
  _KeyColor keyColor, {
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

  canvas.drawCircle(rect.center, s * 0.39,
      Paint()..color = keyColor.tint.withValues(alpha: 0.8));

  final keyPaint = Paint()..color = keyColor.color;
  final strokePaint = Paint()
    ..color = Colors.black87
    ..style = PaintingStyle.stroke
    ..strokeWidth = max(1.0, s * 0.045);

  final bowCenter = Offset(cx - s * 0.18, cy);
  final bowR = s * 0.20;
  canvas.drawCircle(bowCenter, bowR, keyPaint);
  canvas.drawCircle(bowCenter, bowR, strokePaint);
  canvas.drawCircle(bowCenter, bowR * 0.42, Paint()..color = Colors.white);

  final shaft = RRect.fromRectAndRadius(
    Rect.fromLTWH(cx - s * 0.02, cy - s * 0.06, s * 0.38, s * 0.12),
    Radius.circular(s * 0.04),
  );
  canvas.drawRRect(shaft, keyPaint);
  canvas.drawRRect(shaft, strokePaint);

  canvas.drawRect(
      Rect.fromLTWH(cx + s * 0.14, cy + s * 0.04, s * 0.07, s * 0.14), keyPaint);
  canvas.drawRect(
      Rect.fromLTWH(cx + s * 0.25, cy + s * 0.04, s * 0.07, s * 0.11), keyPaint);
}

void _drawFirecracker(Canvas canvas, Rect rect, {double pulse = 0.0}) {
  final cx = rect.center.dx;
  final cy = rect.center.dy + rect.height * 0.06;
  final w = rect.width * 0.28;
  final h = rect.height * 0.52;

  canvas.drawCircle(
    rect.center,
    rect.width * 0.44,
    Paint()..color = Colors.red.withValues(alpha: 0.14 + 0.08 * sin(pulse * 6)),
  );

  canvas.save();
  canvas.translate(cx, cy);
  canvas.rotate(-0.22);

  final tube = RRect.fromRectAndRadius(
    Rect.fromCenter(center: Offset.zero, width: w, height: h),
    Radius.circular(w * 0.25),
  );
  canvas.drawRRect(
    tube,
    Paint()
      ..shader = const LinearGradient(
        colors: [Color(0xFFFF1744), Color(0xFFB71C1C)],
      ).createShader(tube.outerRect),
  );

  final gold = Paint()..color = const Color(0xFFFFD54F);
  canvas.drawRect(
      Rect.fromCenter(
          center: Offset(0, -h * 0.26), width: w * 1.04, height: h * 0.12),
      gold);
  canvas.drawRect(
      Rect.fromCenter(
          center: Offset(0, h * 0.26), width: w * 1.04, height: h * 0.12),
      gold);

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

void _drawPocketWatch(Canvas canvas, Rect rect) {
  final cx = rect.center.dx;
  final cy = rect.center.dy + rect.height * 0.05;
  final r = rect.width * 0.31;

  canvas.drawCircle(
    Offset(cx, cy - r * 1.08),
    r * 0.26,
    Paint()
      ..color = const Color(0xFFD4A017)
      ..style = PaintingStyle.stroke
      ..strokeWidth = max(1.5, r * 0.15),
  );
  canvas.drawCircle(
      Offset(cx, cy), r, Paint()..color = const Color(0xFF00897B));
  canvas.drawCircle(
    Offset(cx, cy),
    r,
    Paint()
      ..color = const Color(0xFFFFD54F)
      ..style = PaintingStyle.stroke
      ..strokeWidth = max(1.5, r * 0.12),
  );
  canvas.drawCircle(
      Offset(cx, cy), r * 0.76, Paint()..color = const Color(0xFFFFFBF2));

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

void _drawMemoryItem(Canvas canvas, Rect rect, _MemoryItem kind) {
  final cx = rect.center.dx;
  final cy = rect.center.dy;
  final s = rect.width;

  canvas.drawCircle(rect.center, s * 0.42,
      Paint()..color = Colors.white.withValues(alpha: 0.94));
  canvas.drawCircle(
    rect.center,
    s * 0.42,
    Paint()
      ..color = kind.color.withValues(alpha: 0.50)
      ..style = PaintingStyle.stroke
      ..strokeWidth = max(1.1, s * 0.035),
  );

  switch (kind.category) {
    case _MemoryCategory.marketTreat:
      canvas.drawCircle(
          Offset(cx, cy + s * 0.04), s * 0.24, Paint()..color = kind.color);
      canvas.drawCircle(
          Offset(cx, cy + s * 0.04),
          s * 0.14,
          Paint()..color = const Color(0xFFFFF8E1));
      canvas.drawCircle(
          Offset(cx, cy + s * 0.04), s * 0.07, Paint()..color = kind.color);
      break;

    case _MemoryCategory.culturalHoliday:
      final lantern = RRect.fromRectAndRadius(
        Rect.fromCenter(
            center: Offset(cx, cy + s * 0.02),
            width: s * 0.42,
            height: s * 0.46),
        Radius.circular(s * 0.18),
      );
      canvas.drawRRect(lantern, Paint()..color = kind.color);
      canvas.drawRect(
        Rect.fromCenter(
            center: Offset(cx, cy - s * 0.22),
            width: s * 0.24,
            height: s * 0.08),
        Paint()..color = const Color(0xFFFFD54F),
      );
      canvas.drawLine(
        Offset(cx, cy + s * 0.25),
        Offset(cx, cy + s * 0.36),
        Paint()
          ..color = const Color(0xFFFFD54F)
          ..strokeWidth = max(1.4, s * 0.045),
      );
      break;

    case _MemoryCategory.floraAndFauna:
      for (int i = 0; i < 5; i++) {
        final a = i * 2 * pi / 5 - pi / 2;
        canvas.drawCircle(
          Offset(cx + cos(a) * s * 0.15, cy + sin(a) * s * 0.15),
          s * 0.12,
          Paint()..color = kind.color.withValues(alpha: 0.85),
        );
      }
      canvas.drawCircle(
          Offset(cx, cy), s * 0.10, Paint()..color = const Color(0xFFFFD54F));
      break;

    case _MemoryCategory.landmark:
      final arch = RRect.fromRectAndCorners(
        Rect.fromCenter(
            center: Offset(cx, cy + s * 0.04),
            width: s * 0.44,
            height: s * 0.46),
        topLeft: Radius.circular(s * 0.22),
        topRight: Radius.circular(s * 0.22),
      );
      canvas.drawRRect(arch, Paint()..color = kind.color);
      canvas.drawCircle(
          Offset(cx, cy - s * 0.04), s * 0.08, Paint()..color = const Color(0xFFFFE082));
      break;
  }
}

void _drawChubbyCatExplorer(
  Canvas canvas,
  Rect rect, {
  required _MoveDir facing,
  double hopHeight = 0.0,
  bool hasMasterKey = false,
  _KeyColor requiredKeyColor = _KeyColor.gold,
  double animTime = 0.0,
}) {
  final cx = rect.center.dx;
  final cy = rect.center.dy;
  final s = rect.width;

  final shadowScale = (1.0 - hopHeight * 0.65).clamp(0.45, 1.0);
  canvas.drawOval(
    Rect.fromCenter(
      center: Offset(cx, cy + s * 0.38),
      width: s * 0.74 * shadowScale,
      height: s * 0.24 * shadowScale,
    ),
    Paint()..color = Colors.black.withValues(alpha: 0.30),
  );

  final liftY = -hopHeight * s * 0.72;
  final bodyCy = cy + liftY;
  final outline = Paint()
    ..color = const Color(0xFF4E2A1E)
    ..style = PaintingStyle.stroke
    ..strokeWidth = max(1.2, s * 0.036);

  final wag = sin(animTime * 5.0) * s * 0.04;
  final tailBase = Offset(cx - facing.dx * s * 0.30, bodyCy + s * 0.18);
  final tailTip =
      Offset(cx - facing.dx * s * 0.46, bodyCy - s * 0.04 + wag);
  canvas.drawLine(
    tailBase,
    tailTip,
    Paint()
      ..color = const Color(0xFFF5A65B)
      ..strokeWidth = max(3.0, s * 0.11)
      ..strokeCap = StrokeCap.round,
  );
  canvas.drawCircle(tailTip, s * 0.065, Paint()..color = const Color(0xFFFFF8EE));

  final bodyRect = Rect.fromCenter(
    center: Offset(cx, bodyCy + s * 0.18),
    width: s * 0.66,
    height: s * 0.46,
  );
  canvas.drawOval(
    bodyRect,
    Paint()
      ..shader = const RadialGradient(
        center: Alignment(-0.2, -0.3),
        colors: [Color(0xFFFFF3DF), Color(0xFFF5B26B)],
      ).createShader(bodyRect),
  );
  canvas.drawOval(bodyRect, outline);

  canvas.drawOval(
    Rect.fromCenter(
        center: Offset(cx - s * 0.14, bodyCy + s * 0.34),
        width: s * 0.17,
        height: s * 0.12),
    Paint()..color = const Color(0xFFFFF8EE),
  );
  canvas.drawOval(
    Rect.fromCenter(
        center: Offset(cx + s * 0.14, bodyCy + s * 0.34),
        width: s * 0.17,
        height: s * 0.12),
    Paint()..color = const Color(0xFFFFF8EE),
  );

  final earPaint = Paint()..color = const Color(0xFFF29F4B);
  final innerEar = Paint()..color = const Color(0xFFF48FB1);

  final leftEar = Path()
    ..moveTo(cx - s * 0.28, bodyCy - s * 0.10)
    ..lineTo(cx - s * 0.32, bodyCy - s * 0.38)
    ..lineTo(cx - s * 0.08, bodyCy - s * 0.22)
    ..close();
  final rightEar = Path()
    ..moveTo(cx + s * 0.28, bodyCy - s * 0.10)
    ..lineTo(cx + s * 0.32, bodyCy - s * 0.38)
    ..lineTo(cx + s * 0.08, bodyCy - s * 0.22)
    ..close();
  canvas.drawPath(leftEar, earPaint);
  canvas.drawPath(leftEar, outline);
  canvas.drawPath(rightEar, earPaint);
  canvas.drawPath(rightEar, outline);
  canvas.drawCircle(
      Offset(cx - s * 0.23, bodyCy - s * 0.24), s * 0.055, innerEar);
  canvas.drawCircle(
      Offset(cx + s * 0.23, bodyCy - s * 0.24), s * 0.055, innerEar);

  final headRect = Rect.fromCenter(
    center: Offset(cx, bodyCy - s * 0.05),
    width: s * 0.72,
    height: s * 0.56,
  );
  canvas.drawOval(
    headRect,
    Paint()
      ..shader = const RadialGradient(
        center: Alignment(-0.25, -0.35),
        colors: [Color(0xFFFFF6E5), Color(0xFFF5B26B)],
      ).createShader(headRect),
  );
  canvas.drawOval(headRect, outline);

  final stripePaint = Paint()
    ..color = const Color(0xFFD97E2A).withValues(alpha: 0.55)
    ..strokeWidth = max(1.1, s * 0.032)
    ..strokeCap = StrokeCap.round;
  canvas.drawLine(Offset(cx, bodyCy - s * 0.31),
      Offset(cx, bodyCy - s * 0.21), stripePaint);
  canvas.drawLine(Offset(cx - s * 0.09, bodyCy - s * 0.29),
      Offset(cx - s * 0.08, bodyCy - s * 0.21), stripePaint);
  canvas.drawLine(Offset(cx + s * 0.09, bodyCy - s * 0.29),
      Offset(cx + s * 0.08, bodyCy - s * 0.21), stripePaint);

  final cheekPaint = Paint()
    ..color = const Color(0xFFFF8A80).withValues(alpha: 0.45);
  canvas.drawOval(
    Rect.fromCenter(
        center: Offset(cx - s * 0.21, bodyCy + s * 0.01),
        width: s * 0.11,
        height: s * 0.07),
    cheekPaint,
  );
  canvas.drawOval(
    Rect.fromCenter(
        center: Offset(cx + s * 0.21, bodyCy + s * 0.01),
        width: s * 0.11,
        height: s * 0.07),
    cheekPaint,
  );

  final lookX = facing.dx * s * 0.04;
  final lookY = facing.dy * s * 0.03;
  final eyePaint = Paint()..color = const Color(0xFF212121);
  for (final ex in [-s * 0.12, s * 0.12]) {
    final eyePos = Offset(cx + ex + lookX, bodyCy - s * 0.07 + lookY);
    canvas.drawCircle(eyePos, s * 0.062, eyePaint);
    canvas.drawCircle(
      eyePos + Offset(-s * 0.02, -s * 0.02),
      s * 0.022,
      Paint()..color = Colors.white,
    );
  }

  canvas.drawOval(
    Rect.fromCenter(
        center: Offset(cx + lookX * 0.8, bodyCy + s * 0.01 + lookY * 0.5),
        width: s * 0.075,
        height: s * 0.055),
    Paint()..color = const Color(0xFFEC407A),
  );

  final whiskerPaint = Paint()
    ..color = const Color(0xFF4E2A1E)
    ..strokeWidth = max(0.9, s * 0.024)
    ..strokeCap = StrokeCap.round;
  for (final dy in [-s * 0.01, s * 0.04]) {
    canvas.drawLine(
      Offset(cx - s * 0.22, bodyCy + dy),
      Offset(cx - s * 0.37, bodyCy + dy - s * 0.015),
      whiskerPaint,
    );
    canvas.drawLine(
      Offset(cx + s * 0.22, bodyCy + dy),
      Offset(cx + s * 0.37, bodyCy + dy - s * 0.015),
      whiskerPaint,
    );
  }

  if (hasMasterKey) {
    final bob = sin(animTime * 8) * s * 0.04;
    final badgeCenter = Offset(cx + s * 0.32, bodyCy - s * 0.34 + bob);
    canvas.drawCircle(badgeCenter, s * 0.17, Paint()..color = Colors.white);
    canvas.drawCircle(
        badgeCenter, s * 0.13, Paint()..color = requiredKeyColor.color);
  }
}

class _MiniCharacterPainter extends CustomPainter {
  final _MoveDir facing;
  final double animTime;

  _MiniCharacterPainter({
    required this.facing,
    required this.animTime,
  });

  @override
  void paint(Canvas canvas, Size size) {
    _drawChubbyCatExplorer(
      canvas,
      Offset.zero & size,
      facing: facing,
      animTime: animTime,
    );
  }

  @override
  bool shouldRepaint(covariant _MiniCharacterPainter old) =>
      old.facing != facing || old.animTime != animTime;
}

class _MiniObjectPainter extends CustomPainter {
  final _MapObjType type;
  final _KeyColor? keyColor;
  final _MemoryItem? treatKind;
  final Color? doorColor;

  _MiniObjectPainter({
    required this.type,
    this.keyColor,
    this.treatKind,
    this.doorColor,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    switch (type) {
      case _MapObjType.door:
        _drawHeritageDoor(canvas, rect, doorColor ?? const Color(0xFF2E7D32),
            readyToOpen: true);
        break;
      case _MapObjType.chest:
        _drawTreasureChest(canvas, rect, keyColor ?? _KeyColor.gold);
        break;
      case _MapObjType.key:
        _drawColoredKey(canvas, rect, keyColor ?? _KeyColor.gold);
        break;
      case _MapObjType.firecracker:
        _drawFirecracker(canvas, rect);
        break;
      case _MapObjType.clock:
        _drawPocketWatch(canvas, rect);
        break;
      case _MapObjType.amulet:
        _drawRewardAmulet(canvas, rect);
        break;
      case _MapObjType.treat:
        _drawMemoryItem(canvas, rect, treatKind ?? _MemoryItem.kopi);
        break;
    }
  }

  @override
  bool shouldRepaint(covariant _MiniObjectPainter old) =>
      old.type != type ||
      old.keyColor != keyColor ||
      old.treatKind != treatKind ||
      old.doorColor != doorColor;
}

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

class _HeritageParkPainter extends CustomPainter {
  final List<List<_TileKind>> grid;
  final List<_CourtyardDoor> doors;
  final bool Function(_CourtyardDoor door) isDoorReady;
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
  final bool hasMasterKey;
  final _KeyColor requiredKeyColor;
  final List<Point<int>> solutionPath;
  final bool showHintPath;
  final double animTime;
  final List<_FloatingPopup> popups;
  final List<_BurstParticle> particles;
  final int currentZone;

  _HeritageParkPainter({
    required this.grid,
    required this.doors,
    required this.isDoorReady,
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
    required this.hasMasterKey,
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

    canvas.drawRect(
        Offset.zero & size, Paint()..color = const Color(0xFF1F3B24));

    canvas.save();
    canvas.translate(originX, originY);

    final minX = max(0, (-originX / tileSize).floor() - 1);
    final maxX =
        min(gridSize - 1, ((size.width - originX) / tileSize).ceil() + 1);
    final minY = max(0, (-originY / tileSize).floor() - 1);
    final maxY =
        min(gridSize - 1, ((size.height - originY) / tileSize).ceil() + 1);

    for (int y = minY; y <= maxY; y++) {
      for (int x = minX; x <= maxX; x++) {
        final rect =
            Rect.fromLTWH(x * tileSize, y * tileSize, tileSize, tileSize);
        _paintTile(canvas, rect, grid[y][x], x, y, tileSize);
      }
    }

    // Hint trail only renders once triggered via the Reward Amulet
    if (showHintPath && solutionPath.length > 1) {
      final trailPaint = Paint()
        ..color = const Color(0xFFFFD54F).withValues(alpha: 0.72)
        ..style = PaintingStyle.stroke
        ..strokeWidth = max(2.6, tileSize * 0.11)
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
          Paint()..color = Colors.white.withValues(alpha: 0.88),
        );
      }
    }

    final s1x = playerX + selectedDir.dx;
    final s1y = playerY + selectedDir.dy;
    final s2x = playerX + selectedDir.dx * 2;
    final s2y = playerY + selectedDir.dy * 2;
    if (isWalkable(s1x, s1y)) {
      if (isWalkable(s2x, s2y)) {
        _drawFullLandingPreview(canvas, s2x, s2y, tileSize);
      } else {
        _drawFullLandingPreview(canvas, s1x, s1y, tileSize);
      }
    }

    for (final door in doors) {
      if (door.x < minX || door.x > maxX || door.y < minY || door.y > maxY) {
        continue;
      }
      final rect = Rect.fromLTWH(
          door.x * tileSize, door.y * tileSize, tileSize, tileSize);
      _drawHeritageDoor(
        canvas,
        rect,
        door.color,
        readyToOpen: !door.opened && isDoorReady(door),
        opened: door.opened,
        animTime: animTime,
      );
    }

    for (final obj in objects) {
      if (obj.collected) continue;
      if (obj.x < minX || obj.x > maxX || obj.y < minY || obj.y > maxY) {
        continue;
      }
      final bob = (obj.type == _MapObjType.key ||
              obj.type == _MapObjType.clock ||
              obj.type == _MapObjType.amulet)
          ? sin(animTime * 4.5 + obj.x * 1.5 + obj.y) * tileSize * 0.05
          : (obj.type == _MapObjType.treat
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
            unlockedReady: hasMasterKey,
            animTime: animTime,
          );
          break;
        case _MapObjType.key:
          _drawColoredKey(
            canvas,
            rect,
            obj.keyColor ?? requiredKeyColor,
            highlightGlow: !hasMasterKey,
            animTime: animTime,
          );
          break;
        case _MapObjType.firecracker:
          _drawFirecracker(canvas, rect, pulse: animTime);
          break;
        case _MapObjType.clock:
          _drawPocketWatch(canvas, rect);
          break;
        case _MapObjType.amulet:
          _drawRewardAmulet(canvas, rect, animTime: animTime);
          break;
        case _MapObjType.treat:
          _drawMemoryItem(canvas, rect, obj.treatKind ?? _MemoryItem.kopi);
          break;
        case _MapObjType.door:
          break;
      }
    }

    final catRect = Rect.fromLTWH(
      playerVisualX * tileSize,
      playerVisualY * tileSize,
      tileSize,
      tileSize,
    );
    _drawChubbyCatExplorer(
      canvas,
      catRect,
      facing: selectedDir,
      hopHeight: playerHopHeight,
      hasMasterKey: hasMasterKey,
      requiredKeyColor: requiredKeyColor,
      animTime: animTime,
    );

    for (final pt in particles) {
      final alpha = (1.0 - pt.age / pt.lifetime).clamp(0.0, 1.0);
      canvas.drawCircle(
        Offset(pt.worldX * tileSize, pt.worldY * tileSize),
        pt.size * alpha,
        Paint()..color = pt.color.withValues(alpha: alpha),
      );
    }

    for (final pop in popups) {
      final t = (pop.age / pop.lifetime).clamp(0.0, 1.0);
      final alpha = (1.0 - t).clamp(0.0, 1.0);
      final pos = Offset(
        pop.worldX * tileSize,
        (pop.worldY - t * 0.78) * tileSize,
      );
      final tp = TextPainter(
        text: TextSpan(
          text: pop.text,
          style: TextStyle(
            color: pop.color.withValues(alpha: alpha),
            fontSize: max(13.0, tileSize * 0.25),
            fontWeight: FontWeight.w900,
            shadows: [
              Shadow(
                  color: Colors.white.withValues(alpha: alpha), blurRadius: 4),
            ],
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      tp.paint(canvas, pos - Offset(tp.width / 2, tp.height / 2));
    }

    canvas.restore();

    _paintDriftingPetals(canvas, size);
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
            ..color =
                Color.lerp(baseColor, const Color(0xFFF6EBD4), 0.35 * hash)!,
        );
        canvas.drawRRect(
          RRect.fromRectAndRadius(stoneRect, Radius.circular(tileSize * 0.1)),
          Paint()
            ..color = const Color(0xFFC5AE82).withValues(alpha: 0.62)
            ..style = PaintingStyle.stroke
            ..strokeWidth = max(0.8, tileSize * 0.025),
        );
        break;

      case _TileKind.grass:
        canvas.drawRect(rect, Paint()..color = const Color(0xFF7CB342));
        canvas.drawOval(
          Rect.fromCenter(
              center: rect.center,
              width: tileSize * 0.56,
              height: tileSize * 0.42),
          Paint()..color = const Color(0xFFD7C8AE),
        );
        canvas.drawCircle(
          rect.topLeft + Offset(tileSize * 0.2, tileSize * 0.22),
          tileSize * 0.065,
          Paint()..color = const Color(0xFFFFF176),
        );
        break;

      case _TileKind.hedge:
        canvas.drawRect(rect, Paint()..color = const Color(0xFF254D29));
        canvas.drawRRect(
          RRect.fromRectAndRadius(
              rect.deflate(tileSize * 0.04), Radius.circular(tileSize * 0.18)),
          Paint()..color = const Color(0xFF2E6B34),
        );
        canvas.drawCircle(
          rect.center + Offset(-tileSize * 0.16, -tileSize * 0.14),
          tileSize * 0.26,
          Paint()..color = const Color(0xFF3E8E41),
        );
        canvas.drawCircle(
          rect.center + Offset(tileSize * 0.16, tileSize * 0.12),
          tileSize * 0.23,
          Paint()..color = const Color(0xFF337838),
        );

        if ((x % 5 == 0) && (y % 5 == 0)) {
          final sway = sin(animTime * 2.4 + x + y) * tileSize * 0.03;
          final lc = rect.center + Offset(sway, 0);
          canvas.drawOval(
            Rect.fromCenter(
                center: lc, width: tileSize * 0.40, height: tileSize * 0.46),
            Paint()..color = const Color(0xFFD32F2F),
          );
          canvas.drawRect(
            Rect.fromCenter(
                center: Offset(lc.dx, lc.dy - tileSize * 0.22),
                width: tileSize * 0.22,
                height: tileSize * 0.08),
            Paint()..color = const Color(0xFFFFD54F),
          );
        }
        break;

      case _TileKind.bridge:
        canvas.drawRect(rect, Paint()..color = const Color(0xFFD7A86E));
        final plankPaint = Paint()
          ..color = const Color(0xFF8D5524)
          ..strokeWidth = max(1.0, tileSize * 0.03);
        final isHorizontal = (x == 5 || x == 10);
        final railPaint = Paint()..color = const Color(0xFF8E2424);
        if (isHorizontal) {
          for (final frac in [0.25, 0.5, 0.75]) {
            canvas.drawLine(
              Offset(rect.left + tileSize * frac, rect.top),
              Offset(rect.left + tileSize * frac, rect.bottom),
              plankPaint,
            );
          }
          canvas.drawRect(
              Rect.fromLTWH(rect.left, rect.top, tileSize, tileSize * 0.12),
              railPaint);
          canvas.drawRect(
              Rect.fromLTWH(rect.left, rect.bottom - tileSize * 0.12, tileSize,
                  tileSize * 0.12),
              railPaint);
        } else {
          for (final frac in [0.25, 0.5, 0.75]) {
            canvas.drawLine(
              Offset(rect.left, rect.top + tileSize * frac),
              Offset(rect.right, rect.top + tileSize * frac),
              plankPaint,
            );
          }
          canvas.drawRect(
              Rect.fromLTWH(rect.left, rect.top, tileSize * 0.12, tileSize),
              railPaint);
          canvas.drawRect(
              Rect.fromLTWH(rect.right - tileSize * 0.12, rect.top,
                  tileSize * 0.12, tileSize),
              railPaint);
        }
        break;

      case _TileKind.pond:
        canvas.drawRect(rect, Paint()..color = const Color(0xFF7CB342));
        canvas.drawRRect(
          RRect.fromRectAndRadius(
              rect.deflate(tileSize * 0.05), Radius.circular(tileSize * 0.34)),
          Paint()..color = const Color(0xFF9E9E9E),
        );
        final waterRect = rect.deflate(tileSize * 0.11);
        canvas.drawRRect(
          RRect.fromRectAndRadius(waterRect, Radius.circular(tileSize * 0.28)),
          Paint()
            ..shader = const RadialGradient(
              colors: [Color(0xFF4DD0E1), Color(0xFF007791)],
            ).createShader(waterRect),
        );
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
              height: tileSize * 0.22),
          Paint()..color = const Color(0xFFFF7043),
        );
        canvas.restore();
        break;
    }
  }

  void _drawFullLandingPreview(Canvas canvas, int gx, int gy, double cell) {
    final rect =
        Rect.fromLTWH(gx * cell, gy * cell, cell, cell).deflate(cell * 0.10);
    canvas.drawRRect(
      RRect.fromRectAndRadius(rect, Radius.circular(cell * 0.18)),
      Paint()..color = kFullColor.withValues(alpha: 0.18),
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(rect, Radius.circular(cell * 0.18)),
      Paint()
        ..color = kFullColor.withValues(alpha: 0.78)
        ..style = PaintingStyle.stroke
        ..strokeWidth = max(1.8, cell * 0.04),
    );
  }

  void _paintDriftingPetals(Canvas canvas, Size size) {
    final petalPaint = Paint()
      ..color = const Color(0xFFFFC1D9).withValues(alpha: 0.48);
    for (int i = 0; i < 10; i++) {
      final speed = 18.0 + (i % 4) * 7.0;
      final px = ((i * 97.3 + animTime * speed) % (size.width + 40)) - 20;
      final py =
          ((i * 63.7 + animTime * (speed * 0.65)) % (size.height + 40)) - 20;
      canvas.save();
      canvas.translate(px + sin(animTime * 2.2 + i) * 6.0, py);
      canvas.rotate(animTime * 1.4 + i);
      canvas.drawOval(const Rect.fromLTWH(-4.5, -2.5, 9.0, 5.0), petalPaint);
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
    canvas.drawRRect(pillRect,
        Paint()..color = const Color(0xFF5D2A18).withValues(alpha: 0.86));
    canvas.drawRRect(
      pillRect,
      Paint()
        ..color = const Color(0xFFD4A017)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.2,
    );
    tp.paint(canvas, Offset(pillRect.left + 8, pillRect.top + 5));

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
        final arrowPos = Offset(gx.clamp(margin, size.width - margin),
            gy.clamp(margin, size.height - margin));

        canvas.save();
        canvas.translate(arrowPos.dx, arrowPos.dy);
        canvas.rotate(angle);
        final tri = Path()
          ..moveTo(12, 0)
          ..lineTo(-8, -8)
          ..lineTo(-4, 0)
          ..lineTo(-8, 8)
          ..close();
        canvas.drawPath(tri, Paint()..color = const Color(0xFFFFD54F));
        canvas.drawPath(
          tri,
          Paint()
            ..color = const Color(0xFF5D2A18)
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.6,
        );
        canvas.restore();
      }
    }
  }

  @override
  bool shouldRepaint(covariant _HeritageParkPainter old) => true;
}