import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../models/hazard_record.dart';
import '../models/road_hazard.dart';
import 'hazard_store.dart';

enum CloudSyncState {
  localOnly,
  idle,
  syncing,
  error,
}

/// Offline-first Supabase PostgREST synchronization adapter.
///
/// Never blocks inference or warning generation. Credentials are injected at
/// build time via `--dart-define=SUPABASE_URL=...` and
/// `--dart-define=SUPABASE_ANON_KEY=...` (or runtime settings), with zero
/// secrets committed to source control.
class CloudSyncService extends ChangeNotifier {
  CloudSyncService(
    this._hazardStore, {
    http.Client? httpClient,
  }) : _client = httpClient ?? http.Client();

  final HazardStore _hazardStore;
  final http.Client _client;

  final String _envUrl = const String.fromEnvironment('SUPABASE_URL', defaultValue: '');
  final String _envAnonKey = const String.fromEnvironment('SUPABASE_ANON_KEY', defaultValue: '');
  String _runtimeUrl = '';
  String _runtimeKey = '';

  CloudSyncState _state = CloudSyncState.localOnly;
  String _statusMessage = 'Local SQLite only (cloud credentials not configured)';
  DateTime? _lastSyncedAt;
  int _syncedCount = 0;

  String get supabaseUrl => _runtimeUrl.isNotEmpty ? _runtimeUrl : _envUrl;
  String get supabaseAnonKey => _runtimeKey.isNotEmpty ? _runtimeKey : _envAnonKey;
  bool get isConfigured => supabaseUrl.isNotEmpty && supabaseAnonKey.isNotEmpty;
  CloudSyncState get state => isConfigured ? _state : CloudSyncState.localOnly;
  String get statusMessage => _statusMessage;
  DateTime? get lastSyncedAt => _lastSyncedAt;
  int get syncedCount => _syncedCount;

  void configure({required String url, required String anonKey}) {
    _runtimeUrl = url.trim();
    _runtimeKey = anonKey.trim();
    if (isConfigured) {
      _state = CloudSyncState.idle;
      _statusMessage = 'Supabase configured (ready to sync)';
    } else {
      _state = CloudSyncState.localOnly;
      _statusMessage = 'Local SQLite only (cloud credentials not configured)';
    }
    notifyListeners();
  }

  /// Synchronizes queued local hazards to Supabase `road_hazards` table using
  /// upsert deduplication on `dedup_key`. Safe to call periodically or manually.
  Future<int> syncPendingHazards() async {
    if (!isConfigured) {
      _state = CloudSyncState.localOnly;
      _statusMessage = 'Local-only mode: SQLite persistence active without cloud sync';
      notifyListeners();
      return 0;
    }
    if (_state == CloudSyncState.syncing) return 0;

    _state = CloudSyncState.syncing;
    _statusMessage = 'Synchronizing pending hazards...';
    notifyListeners();

    try {
      final pending = await _hazardStore.fetchPendingSyncHazards(limit: 50);
      if (pending.isEmpty) {
        _state = CloudSyncState.idle;
        _statusMessage = 'All local hazards synchronized';
        notifyListeners();
        return 0;
      }

      final base = supabaseUrl.endsWith('/')
          ? supabaseUrl.substring(0, supabaseUrl.length - 1)
          : supabaseUrl;
      final uri = Uri.parse('$base/rest/v1/road_hazards?on_conflict=dedup_key');

      final body = pending.map((h) => {
            'dedup_key': h.dedupKey,
            'hazard_class': h.hazardClass.key,
            'observation_lat': h.observationLat,
            'observation_lon': h.observationLon,
            'estimated_hazard_lat': h.estimatedHazardLat,
            'estimated_hazard_lon': h.estimatedHazardLon,
            'location_accuracy_m': h.locationAccuracyMeters,
            'bearing_deg': h.bearingDegrees,
            'confidence': h.confidence,
            'severity': h.severity,
            'repeat_count': h.repeatCount,
            'sensor_corroborated': h.sensorCorroborated,
            'source': h.source,
            'first_observed_at': h.firstObservedAt.toIso8601String(),
            'last_confirmed_at': h.lastConfirmedAt.toIso8601String(),
          }).toList();

      final response = await _client
          .post(
            uri,
            headers: {
              'Content-Type': 'application/json',
              'apikey': supabaseAnonKey,
              'Authorization': 'Bearer $supabaseAnonKey',
              'Prefer': 'resolution=merge-duplicates',
            },
            body: jsonEncode(body),
          )
          .timeout(const Duration(seconds: 6));

      if (response.statusCode >= 200 && response.statusCode < 300) {
        final ids = pending.map((h) => h.id).whereType<int>().toList();
        await _hazardStore.markSyncStatus(ids, SyncStatus.synced);
        _syncedCount += ids.length;
        _lastSyncedAt = DateTime.now();
        _state = CloudSyncState.idle;
        _statusMessage = 'Synced ${ids.length} hazard record(s)';
        notifyListeners();
        return ids.length;
      } else {
        final ids = pending.map((h) => h.id).whereType<int>().toList();
        await _hazardStore.markSyncStatus(ids, SyncStatus.failed);
        _state = CloudSyncState.error;
        _statusMessage = 'Sync HTTP ${response.statusCode} (queued locally for retry)';
        notifyListeners();
        return 0;
      }
    } catch (e) {
      _state = CloudSyncState.error;
      _statusMessage = 'Offline or sync error (queued locally): $e';
      notifyListeners();
      return 0;
    }
  }
}
