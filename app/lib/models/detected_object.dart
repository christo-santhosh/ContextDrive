import 'dart:ui';

enum RoadObjectType {
  roadVehicle,
  vulnerableRoadUser,
  roadHazard,
  ignored,
}

/// Normalizes class names across COCO (`yolo26n`) and RoadGuard (`roadguard_yolov8n_int8`)
/// so physical camera, CARLA virtual camera, and replay pipelines produce consistent
/// semantic categories and stable tracker groups.
abstract final class DetectionLabelNormalizer {
  static const Set<String> vehicleLabels = {
    'car',
    'truck',
    'bus',
    'motorcycle',
    'motorbike',
    'van',
    'suv',
    'road_vehicle',
  };

  static const Set<String> vruLabels = {
    'person',
    'pedestrian',
    'bicycle',
    'cyclist',
    'rider',
  };

  static const Map<String, String> roadHazardAliases = {
    'pothole': 'pothole',
    'longitudinal crack': 'longitudinal_crack',
    'longitudinal_crack': 'longitudinal_crack',
    'transverse crack': 'transverse_crack',
    'transverse_crack': 'transverse_crack',
    'alligator crack': 'alligator_crack',
    'alligator_crack': 'alligator_crack',
    'speed breaker': 'speed_breaker',
    'speed_breaker': 'speed_breaker',
    'speed bump': 'speed_breaker',
    'bump': 'speed_breaker',
  };

  static String normalizeLabel(String rawLabel) {
    final lower = rawLabel.trim().toLowerCase();
    if (lower == 'motorbike') return 'motorcycle';
    if (lower == 'pedestrian') return 'person';
    if (lower == 'cyclist') return 'bicycle';
    if (roadHazardAliases.containsKey(lower)) {
      return roadHazardAliases[lower]!;
    }
    return lower;
  }

  static RoadObjectType classify(String rawLabel) {
    final norm = normalizeLabel(rawLabel);
    if (roadHazardAliases.containsValue(norm)) {
      return RoadObjectType.roadHazard;
    }
    if (vruLabels.contains(norm)) {
      return RoadObjectType.vulnerableRoadUser;
    }
    if (vehicleLabels.contains(norm)) {
      return RoadObjectType.roadVehicle;
    }
    return RoadObjectType.ignored;
  }

  /// Tracker identity group prevents class flickering (e.g. `car` <-> `truck`)
  /// from splitting a single tracked object into new tracks while preserving
  /// the specific semantic label (`truck`, `bus`, `person`, `bicycle`) for
  /// thresholds and explanations.
  static String trackingGroupFor(String rawLabel, RoadObjectType type) {
    final norm = normalizeLabel(rawLabel);
    switch (type) {
      case RoadObjectType.roadVehicle:
        return 'road_vehicle';
      case RoadObjectType.vulnerableRoadUser:
        return norm == 'bicycle' ? 'cyclist' : 'pedestrian';
      case RoadObjectType.roadHazard:
        return norm;
      case RoadObjectType.ignored:
        return 'ignored';
    }
  }
}

class DetectedObject {
  final String label;
  final String rawLabel;
  final String trackingGroup;
  final double confidence;
  final Rect boundingBox;
  final int trackingId;
  final RoadObjectType type;

  DetectedObject({
    required String label,
    String? rawLabel,
    String? trackingGroup,
    required this.confidence,
    required this.boundingBox,
    this.trackingId = 0,
    required this.type,
  })  : rawLabel = rawLabel ?? label,
        label = DetectionLabelNormalizer.normalizeLabel(label),
        trackingGroup = trackingGroup ??
            DetectionLabelNormalizer.trackingGroupFor(label, type);

  bool get isTrafficActor =>
      type == RoadObjectType.roadVehicle ||
      type == RoadObjectType.vulnerableRoadUser;
}
