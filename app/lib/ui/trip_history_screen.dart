import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';

import '../managers/risk_manager.dart';
import '../models/context_vector.dart';
import '../models/hazard_record.dart';
import '../models/risk_event.dart';
import '../services/cloud_sync_service.dart';

/// Trip History & Analytics screen displaying persisted SQLite trip sessions,
/// filterable risk events, Supabase cloud synchronization controls, and
/// genuine CSV/JSON export.
class TripHistoryScreen extends StatefulWidget {
  const TripHistoryScreen({super.key});

  @override
  State<TripHistoryScreen> createState() => _TripHistoryScreenState();
}

class _TripHistoryScreenState extends State<TripHistoryScreen> {
  List<TripSessionRecord> _sessions = const [];
  List<RiskEvent> _events = const [];
  RiskEventDomain? _domainFilter;
  bool _highOnly = false;
  bool _isLoading = false;
  bool _loadScheduled = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_loadScheduled) {
      _loadScheduled = true;
      _reload();
    }
  }

  Future<void> _reload() async {
    if (!mounted) return;
    setState(() => _isLoading = true);
    try {
      final rm = context.read<RiskManager>();
      final sessions = await rm.hazardStore.fetchTripSessions();
      final events = await rm.hazardStore.fetchRiskEvents(limit: 200);
      if (!mounted) return;
      setState(() {
        _sessions = sessions;
        _events = events.isNotEmpty ? events : rm.recentAlerts;
      });
    } catch (_) {
      final rm = context.read<RiskManager>();
      if (mounted) {
        setState(() {
          _events = rm.recentAlerts;
        });
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  Future<void> _exportCsv() async {
    final rm = context.read<RiskManager>();
    try {
      final csv = await rm.hazardStore.exportHazardsAsCsv();
      await SharePlus.instance.share(
        ShareParams(text: csv, subject: 'ContextDrive 2.0 Hazards Export (CSV)'),
      );
    } catch (e) {
      _showToast('CSV export failed: $e');
    }
  }

  Future<void> _exportJson() async {
    final rm = context.read<RiskManager>();
    try {
      final jsonStr = await rm.hazardStore.exportAsJson();
      await SharePlus.instance.share(
        ShareParams(text: jsonStr, subject: 'ContextDrive 2.0 Session Export (JSON)'),
      );
    } catch (e) {
      _showToast('JSON export failed: $e');
    }
  }

  void _showToast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  @override
  Widget build(BuildContext context) {
    return Consumer<RiskManager>(
      builder: (context, rm, _) {
        final cloud = rm.cloudSyncService;
        final filteredEvents = _events.where((e) {
          if (_domainFilter != null && e.domain != _domainFilter) return false;
          if (_highOnly &&
              e.level != RiskLevel.high &&
              e.level != RiskLevel.critical) {
            return false;
          }
          return true;
        }).toList();

        return ListView(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
          children: [
            // Export + Cloud Sync Actions
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: const Color(0xFF141820),
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: Colors.white12),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Icon(Icons.cloud_sync_outlined, color: Colors.cyanAccent, size: 18),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'Cloud Sync: ${cloud.state.name.toUpperCase()}',
                          style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold),
                        ),
                      ),
                      TextButton.icon(
                        onPressed: () async {
                          final count = await cloud.syncPendingHazards();
                          _showToast('Synced $count hazards (${cloud.statusMessage})');
                        },
                        icon: const Icon(Icons.sync, size: 16, color: Colors.cyanAccent),
                        label: const Text('Sync', style: TextStyle(color: Colors.cyanAccent)),
                      ),
                    ],
                  ),
                  Text(
                    cloud.statusMessage,
                    style: const TextStyle(color: Colors.white60, fontSize: 12),
                  ),
                  if (cloud.state == CloudSyncState.localOnly)
                    const Text(
                      'Configure Supabase URL & Anon Key in Settings or via --dart-define for optional cloud upload.',
                      style: TextStyle(color: Colors.white38, fontSize: 11),
                    ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: _exportCsv,
                          icon: const Icon(Icons.table_view, size: 16),
                          label: const Text('Export CSV'),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: _exportJson,
                          icon: const Icon(Icons.data_object, size: 16),
                          label: const Text('Export JSON'),
                        ),
                      ),
                      const SizedBox(width: 6),
                      IconButton(
                        tooltip: 'Refresh history',
                        icon: _isLoading
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(strokeWidth: 2),
                              )
                            : const Icon(Icons.refresh, color: Colors.white70),
                        onPressed: _reload,
                      ),
                    ],
                  ),
                ],
              ),
            ),

            const SizedBox(height: 14),

            // Current Active Trip Summary + Past Sessions
            const Text(
              'Trip Sessions',
              style: TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 8),
            if (_sessions.isEmpty)
              Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: const Color(0xFF141820),
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: Colors.white12),
                ),
                child: Text(
                  'Active Session: ${rm.currentSessionId} (${rm.currentSessionSource}) • '
                  '${rm.tripDistanceKm.toStringAsFixed(2)} km • '
                  'Hazards logged: ${rm.roadHazardsLoggedCount}',
                  style: const TextStyle(color: Colors.white70, fontSize: 12.5),
                ),
              )
            else
              ..._sessions.take(5).map(
                    (s) => Container(
                      margin: const EdgeInsets.only(bottom: 8),
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: const Color(0xFF141820),
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(color: Colors.white12),
                      ),
                      child: Row(
                        children: [
                          const Icon(Icons.directions_car, color: Colors.cyanAccent, size: 20),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  '${s.source.toUpperCase()} • ${s.startedAt.toIso8601String().substring(0, 16).replaceAll('T', ' ')}',
                                  style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600, fontSize: 12.5),
                                ),
                                Text(
                                  'Dist: ${s.distanceKm.toStringAsFixed(2)} km • '
                                  'Avg Safety: ${s.averageSafetyScore.toStringAsFixed(0)}/100 • '
                                  'Warnings: ${s.collisionWarnings} • Hazards: ${s.roadHazardsDetected}',
                                  style: const TextStyle(color: Colors.white60, fontSize: 11.5),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),

            const SizedBox(height: 14),

            // Filterable Timeline
            const Text(
              'Risk Event Timeline',
              style: TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 8),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  FilterChip(
                    label: const Text('All'),
                    selected: _domainFilter == null && !_highOnly,
                    onSelected: (_) => setState(() {
                      _domainFilter = null;
                      _highOnly = false;
                    }),
                  ),
                  const SizedBox(width: 6),
                  FilterChip(
                    label: const Text('High/Critical'),
                    selected: _highOnly,
                    onSelected: (v) => setState(() => _highOnly = v),
                  ),
                  const SizedBox(width: 6),
                  ...RiskEventDomain.values.map(
                    (d) => Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: FilterChip(
                        label: Text(d.name),
                        selected: _domainFilter == d,
                        onSelected: (v) => setState(() => _domainFilter = v ? d : null),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 8),
            if (filteredEvents.isEmpty)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 20),
                child: Center(
                  child: Text(
                    'No matching risk events recorded yet.',
                    style: TextStyle(color: Colors.white54),
                  ),
                ),
              )
            else
              ...filteredEvents.take(40).map((e) {
                final color = switch (e.level) {
                  RiskLevel.critical => Colors.deepPurpleAccent,
                  RiskLevel.high => Colors.redAccent,
                  RiskLevel.moderate => Colors.orangeAccent,
                  RiskLevel.low => Colors.greenAccent,
                };
                return Container(
                  margin: const EdgeInsets.only(bottom: 8),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: const Color(0xFF141820),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: color.withValues(alpha: 0.45)),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Text(
                            '${e.level.name.toUpperCase()} (${e.domain.name})',
                            style: TextStyle(color: color, fontWeight: FontWeight.bold, fontSize: 12),
                          ),
                          const Spacer(),
                          Text(
                            '${e.source} • ${e.timestamp.toIso8601String().substring(11, 19)}',
                            style: const TextStyle(color: Colors.white54, fontSize: 11),
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(e.reason, style: const TextStyle(color: Colors.white, fontSize: 13)),
                      if (e.recommendation.isNotEmpty)
                        Text(
                          e.recommendation,
                          style: const TextStyle(color: Colors.white70, fontSize: 11.5),
                        ),
                    ],
                  ),
                );
              }),
          ],
        );
      },
    );
  }
}
