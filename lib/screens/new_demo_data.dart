import 'dart:math';
import '../screens/training_session.dart';
import '../screens/training_history_service.dart';

/// TESTING ONLY. Adds three weeks of realistic progressive sessions covering:
/// - Warm-Up & Cool-Down
/// - Treasure Hunt (Sensor) & Treasure Hunt (Sensor Port)
/// - Treasure Hunt V2 (Sensor) & Treasure Hunt V2 (Sensor Port)
/// Delete this file (and its uses in progress_screen.dart) before real use.
void loadDemoSessions() {
  final service = TrainingHistoryService.instance;
  final rnd = Random(7); // fixed seed = reproducible demo data
  final now = DateTime.now();

  const activities = [
    'Warm-Up',
    'Treasure Hunt (Sensor)',
    'Treasure Hunt (Sensor Port)',
    'Treasure Hunt V2 (Sensor)',
    'Treasure Hunt V2 (Sensor Port)',
    'Cool-Down',
  ];

  // Ensure every single activity appears multiple times across the 3 weeks
  var rotationIndex = 0;
  var id = 0;

  for (var daysAgo = 20; daysAgo >= 0; daysAgo--) {
    // Keep realistic rest days, but always train today and on the last 3 days
    if (daysAgo > 2 && rnd.nextInt(10) < 2) continue;

    final progress = (20 - daysAgo) / 20; // 0.0 (oldest) -> 1.0 (today)
    final sessionsToday = daysAgo == 0 ? 3 : 2 + rnd.nextInt(2);

    for (var i = 0; i < sessionsToday; i++) {
      // Cycle systematically through all 6 activities with slight variety
      final activity = (i == 0 && daysAgo % 2 == 0)
          ? 'Warm-Up'
          : (i == sessionsToday - 1 && daysAgo % 2 == 0)
              ? 'Cool-Down'
              : activities[rotationIndex++ % activities.length];

      final isV2 = activity.startsWith('Treasure Hunt V2');
      final isV1 = activity.startsWith('Treasure Hunt (');
      final isWarmOrCool = activity == 'Warm-Up' || activity == 'Cool-Down';

      final attempts = isV2 ? 12 : (isV1 ? 10 : 10);
      final presses = isV2 ? 26 : (isV1 ? 20 : 18);

      final correct = (attempts *
              (0.48 + 0.38 * progress + (rnd.nextDouble() - 0.5) * 0.14))
          .round()
          .clamp(1, attempts)
          .toInt();

      final full = (presses *
              (0.35 + 0.42 * progress + (rnd.nextDouble() - 0.5) * 0.14))
          .round()
          .clamp(0, presses)
          .toInt();
      final half = ((presses - full) * 0.65).round();
      final none = (presses - full - half).clamp(0, presses).toInt();

      final mrcTier = 3 + (progress * 2.2).floor().clamp(0, 2);
      final levelNum = 1 + (progress * 2.3).floor().clamp(0, 2);

      final String difficulty;
      final String notes;
      if (isV2) {
        final score = 18 + (progress * 55).round() + rnd.nextInt(12);
        final snorkles = (correct / 2).ceil();
        final modeTag =
            activity.contains('Port') ? 'USB Serial Port' : 'HTTP Sensor';
        difficulty = 'MRC $mrcTier • Lv $levelNum';
        notes = '$modeTag • Score $score • Snorkles $snorkles';
      } else if (isV1) {
        final modeTag =
            activity.contains('Port') ? 'USB Serial Port' : 'HTTP Sensor';
        difficulty = 'MRC $mrcTier';
        notes = '$modeTag • Auto-path treasure reached';
      } else if (isWarmOrCool) {
        difficulty = 'Level $levelNum';
        notes = activity == 'Warm-Up'
            ? 'Baseline Light Chase recorded'
            : 'Post-session Light Chase comparison';
      } else {
        difficulty = 'Level $levelNum';
        notes = '';
      }

      final date = DateTime(
        now.year,
        now.month,
        now.day - daysAgo,
        9 + i * 3,
        rnd.nextInt(60),
      );

      service.addSession(TrainingSession(
        id: 'demo-${id++}',
        activity: activity,
        date: date,
        difficulty: difficulty,
        durationSeconds: (isV2 ? 150 : 110) + rnd.nextInt(160),
        correctAttempts: correct,
        incorrectAttempts: attempts - correct,
        fullPresses: full,
        halfPresses: half,
        noPresses: none,
        completed: rnd.nextInt(10) > 0,
        notes: notes,
      ));
    }
  }
}