import 'package:flutter/material.dart';
import 'push_input.dart';
import 'serial_sensor_service.dart';

class PushPointScreen extends StatefulWidget {
  const PushPointScreen({super.key});

  @override
  State<PushPointScreen> createState() => _PushPointScreenState();
}

class _PushPointScreenState extends State<PushPointScreen> {
  final SerialSensorService _service = SerialSensorService.instance;

  Color _pressColor(PressResult r) {
    switch (r) {
      case PressResult.full:
        return kFullColor;
      case PressResult.half:
        return kHalfColor;
      case PressResult.none:
        return kNoneColor;
    }
  }

  String _pressLabel(PressResult r) {
    switch (r) {
      case PressResult.full:
        return 'FULL PRESS';
      case PressResult.half:
        return 'HALF PRESS';
      case PressResult.none:
        return 'NO PRESS';
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('PushPoint System Monitor')),
      body: AnimatedBuilder(
        animation: _service,
        builder: (context, _) {
          final overallColor = _pressColor(_service.currentPress);
          return ListView(
            padding: const EdgeInsets.all(16.0),
            children: [
              // USB Connection Bar
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Expanded(
                    child: Text(
                      _service.statusText,
                      style: const TextStyle(
                        color: Colors.blueGrey,
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  if (!_service.isConnected)
                    ElevatedButton.icon(
                      onPressed: _service.connect,
                      icon: const Icon(Icons.usb),
                      label: const Text('Connect Port'),
                    )
                  else
                    OutlinedButton.icon(
                      onPressed: _service.disconnect,
                      icon: const Icon(Icons.link_off),
                      label: const Text('Disconnect'),
                    ),
                ],
              ),
              const SizedBox(height: 6),
              const Text(
                'Connection stays active when you navigate to games.',
                style: TextStyle(fontSize: 12, color: Colors.black54),
              ),
              const Divider(height: 24),

              // Overall Combined Press Banner
              Card(
                color: overallColor.withValues(alpha: 0.14),
                child: Padding(
                  padding: const EdgeInsets.all(14.0),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Text(
                                'Overall Detected Input State',
                                style: TextStyle(
                                    fontSize: 12, color: Colors.black54),
                              ),
                              Text(
                                _pressLabel(_service.currentPress),
                                style: TextStyle(
                                  fontSize: 22,
                                  fontWeight: FontWeight.bold,
                                  color: overallColor,
                                ),
                              ),
                            ],
                          ),
                          Chip(
                            avatar: Icon(
                              _service.nfcConfirmed
                                  ? Icons.verified
                                  : Icons.nfc_rounded,
                              size: 18,
                              color: _service.nfcConfirmed
                                  ? kFullColor
                                  : Colors.black45,
                            ),
                            label: Text(
                              _service.nfcConfirmed
                                  ? 'NFC Active'
                                  : 'NFC Standby',
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      // Quick 4-Set Status Row
                      Row(
                        children: _service.sets.map((s) {
                          final c = _pressColor(s.currentPress);
                          return Expanded(
                            child: Container(
                              margin: const EdgeInsets.symmetric(horizontal: 3),
                              padding: const EdgeInsets.symmetric(vertical: 6),
                              decoration: BoxDecoration(
                                color: c.withValues(alpha: 0.18),
                                borderRadius: BorderRadius.circular(8),
                                border: Border.all(color: c),
                              ),
                              child: Column(
                                children: [
                                  Text(
                                    s.label,
                                    style: const TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.bold,
                                    ),
                                  ),
                                  Text(
                                    _pressLabel(s.currentPress)
                                        .replaceAll(' PRESS', ''),
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w700,
                                      color: c,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          );
                        }).toList(),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 12),

              // 4 Individual Sensor Set Cards
              for (final sensorSet in _service.sets) ...[
                _buildSensorSetCard(sensorSet),
                const SizedBox(height: 12),
              ],
            ],
          );
        },
      ),
    );
  }

  Widget _buildSensorSetCard(SensorSetData s) {
    final pressColor = _pressColor(s.currentPress);

    return Card(
      elevation: 2,
      child: Padding(
        padding: const EdgeInsets.all(14.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Header: Set Name, Press Badge, NFC Status Chip
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Row(
                  children: [
                    Text(
                      'Sensor ${s.label}',
                      style: const TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(
                        color: pressColor.withValues(alpha: 0.16),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        _pressLabel(s.currentPress),
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                          color: pressColor,
                        ),
                      ),
                    ),
                  ],
                ),
                Chip(
                  visualDensity: VisualDensity.compact,
                  avatar: Icon(
                    s.nfcConfirmed ? Icons.verified : Icons.nfc_rounded,
                    size: 16,
                    color: s.nfcConfirmed ? kFullColor : Colors.black45,
                  ),
                  label: Text(
                    s.nfcConfirmed ? 'NFC OK' : 'NFC Standby',
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),

            // PN532 NFC UID
            Text(
              'PN532 NFC UID: ${s.nfcUid}',
              style: const TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w600,
                color: Colors.blue,
              ),
            ),
            const Divider(height: 18),

            // SS49E Hall Sensor Section
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Text(
                  'SS49E Hall Sensor',
                  style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14),
                ),
                Text(
                  '${s.hallDepthPct.toStringAsFixed(0)}%',
                  style: const TextStyle(fontWeight: FontWeight.bold),
                ),
              ],
            ),
            const SizedBox(height: 4),
            LinearProgressIndicator(
              value: s.hallDepthPct / 100.0,
              minHeight: 7,
            ),
            const SizedBox(height: 4),
            Text(
              'Raw: ${s.hallRaw}  |  Avg: ${s.hallAvg.toStringAsFixed(1)}  |  ${s.hallVoltageMv.toStringAsFixed(1)} mV',
              style: const TextStyle(fontSize: 12, color: Colors.black87),
            ),
            const SizedBox(height: 12),

            // FSR402 / RFP602 Sensor Section
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Text(
                  'FSR402 / RFP602 Force Sensor',
                  style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14),
                ),
                Text(
                  '${s.fsrDepthPct.toStringAsFixed(0)}%',
                  style: const TextStyle(fontWeight: FontWeight.bold),
                ),
              ],
            ),
            const SizedBox(height: 4),
            LinearProgressIndicator(
              value: s.fsrDepthPct / 100.0,
              minHeight: 7,
            ),
            const SizedBox(height: 4),
            Text(
              'Raw: ${s.fsrRaw}  |  Avg: ${s.fsrAvg.toStringAsFixed(1)}  |  ${s.fsrVoltageMv.toStringAsFixed(1)} mV',
              style: const TextStyle(fontSize: 12, color: Colors.black87),
            ),
          ],
        ),
      ),
    );
  }
}