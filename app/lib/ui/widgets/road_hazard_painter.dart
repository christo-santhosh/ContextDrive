import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../models/detected_object.dart';
import '../../models/frame_metadata.dart';
import '../../models/road_hazard.dart';
import '../../models/tracked_object.dart';

/// Renders bounding boxes over phone or CARLA camera feeds in two explicit modes:
/// - [OverlayMode.driver]: Clean severity-colored boxes with zero IDs, confidence
///   percentages, or internal tracking tags.
/// - [OverlayMode.diagnostics]: Full technical tags, track IDs, ROI guide line,
///   and inference/frame metadata for developer verification.
class RoadHazardOverlayPainter extends CustomPainter {
  final List<DetectedObject> trafficDetections;
  final List<TrackedObject> trackedObjects;
  final List<RoadHazardDetection> roadDetections;
  final List<TrackedRoadHazard> trackedRoadHazards;
  final Size sourceSize;
  final double roadRoiBottomFraction;
  final bool showRoiGuide;
  final OverlayMode overlayMode;
  final String? diagnosticsBanner;
  final int revision;

  const RoadHazardOverlayPainter({
    required this.trafficDetections,
    required this.trackedObjects,
    required this.roadDetections,
    required this.trackedRoadHazards,
    required this.sourceSize,
    this.roadRoiBottomFraction = 0.70,
    this.showRoiGuide = true,
    this.overlayMode = OverlayMode.driver,
    this.diagnosticsBanner,
    this.revision = 0,
  });

  static final Paint _roiPaint = Paint()
    ..color = Colors.amberAccent.withValues(alpha: 0.25)
    ..strokeWidth = 1.0;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;

    final isDiagnostics = overlayMode == OverlayMode.diagnostics;
    final effectiveSource = sourceSize.isEmpty ? size : sourceSize;
    final scale = math.max(
      size.width / effectiveSource.width,
      size.height / effectiveSource.height,
    );
    final renderedWidth = effectiveSource.width * scale;
    final renderedHeight = effectiveSource.height * scale;
    final offsetX = (size.width - renderedWidth) / 2;
    final offsetY = (size.height - renderedHeight) / 2;

    Rect mapBox(Rect norm) => Rect.fromLTRB(
          offsetX + norm.left * renderedWidth,
          offsetY + norm.top * renderedHeight,
          offsetX + norm.right * renderedWidth,
          offsetY + norm.bottom * renderedHeight,
        );

    // Subtle ROI guide rendered in Diagnostics mode only
    if (isDiagnostics && showRoiGuide && roadRoiBottomFraction < 0.99) {
      final roiTopNorm = (1.0 - roadRoiBottomFraction).clamp(0.0, 0.8);
      final roiY = offsetY + roiTopNorm * renderedHeight;
      if (roiY > 0 && roiY < size.height) {
        canvas.drawLine(Offset(0, roiY), Offset(size.width, roiY), _roiPaint);
      }
    }

    // 1. Traffic & VRU boxes
    if (trackedObjects.isNotEmpty) {
      for (final track in trackedObjects) {
        final rect = mapBox(track.smoothedBox);
        final isVru = track.type == RoadObjectType.vulnerableRoadUser;
        final isClosing = track.closingRate == ClosingRate.closing;
        final color = isClosing
            ? Colors.redAccent
            : track.isDevelopingApproach
                ? Colors.orangeAccent
                : isVru
                    ? Colors.cyanAccent
                    : const Color(0xFF00FF88);

        final boxPaint = Paint()
          ..color = color
          ..style = PaintingStyle.stroke
          ..strokeWidth = isClosing ? 3.0 : 2.2;
        canvas.drawRRect(
          RRect.fromRectAndRadius(rect, const Radius.circular(6)),
          boxPaint,
        );

        if (isDiagnostics) {
          final suffix = isClosing
              ? ' CLOSING'
              : track.isDevelopingApproach
                  ? ' APPR'
                  : '';
          _drawTag(
            canvas,
            rect.topLeft,
            '${track.label} #${track.trackId} ${(track.confidence * 100).round()}%$suffix',
            color,
          );
        }
      }
    } else {
      for (final det in trafficDetections) {
        final rect = mapBox(det.boundingBox);
        final isVru = det.type == RoadObjectType.vulnerableRoadUser;
        final color = isVru ? Colors.cyanAccent : const Color(0xFF00FF88);
        final boxPaint = Paint()
          ..color = color
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.2;
        canvas.drawRRect(
          RRect.fromRectAndRadius(rect, const Radius.circular(6)),
          boxPaint,
        );
        if (isDiagnostics) {
          _drawTag(
            canvas,
            rect.topLeft,
            '${det.label} ${(det.confidence * 100).round()}%',
            color,
          );
        }
      }
    }

    // 2. Road-surface hazard boxes
    if (trackedRoadHazards.isNotEmpty) {
      for (final h in trackedRoadHazards) {
        final rect = mapBox(h.smoothedBox);
        final color = colorForHazardClass(h.hazardClass);
        final boxPaint = Paint()
          ..color = color
          ..style = PaintingStyle.stroke
          ..strokeWidth = h.corroboratedByImpact ? 3.2 : 2.4;
        canvas.drawRRect(
          RRect.fromRectAndRadius(rect, const Radius.circular(5)),
          boxPaint,
        );
        if (isDiagnostics) {
          final impactTag = h.corroboratedByImpact ? ' [BUMP]' : '';
          _drawTag(
            canvas,
            rect.topLeft,
            '${h.hazardClass.displayName} ${(h.meanConfidence * 100).round()}%$impactTag',
            color,
          );
        }
      }
    } else {
      for (final h in roadDetections) {
        final rect = mapBox(h.boundingBox);
        final color = colorForHazardClass(h.hazardClass);
        final boxPaint = Paint()
          ..color = color
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.4;
        canvas.drawRRect(
          RRect.fromRectAndRadius(rect, const Radius.circular(5)),
          boxPaint,
        );
        if (isDiagnostics) {
          _drawTag(
            canvas,
            rect.topLeft,
            '${h.hazardClass.displayName} ${(h.confidence * 100).round()}%',
            color,
          );
        }
      }
    }

    if (isDiagnostics && diagnosticsBanner != null && diagnosticsBanner!.isNotEmpty) {
      _drawTag(
        canvas,
        const Offset(10, 26),
        diagnosticsBanner!,
        Colors.cyanAccent,
      );
    }
  }

  static Color colorForHazardClass(RoadHazardClass cls) => switch (cls) {
        RoadHazardClass.pothole => Colors.redAccent,
        RoadHazardClass.speedBreaker => Colors.orangeAccent,
        RoadHazardClass.alligatorCrack => Colors.amberAccent,
        RoadHazardClass.transverseCrack => Colors.yellowAccent,
        RoadHazardClass.longitudinalCrack => const Color(0xFFFFEE58),
      };

  void _drawTag(Canvas canvas, Offset anchor, String label, Color accent) {
    final textPainter = TextPainter(
      text: TextSpan(
        text: label,
        style: const TextStyle(
          color: Colors.black,
          fontSize: 10.5,
          fontWeight: FontWeight.bold,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout(maxWidth: 260);

    final top = math.max(2.0, anchor.dy - textPainter.height - 4);
    final bgRect = Rect.fromLTWH(
      anchor.dx,
      top,
      textPainter.width + 8,
      textPainter.height + 3,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(bgRect, const Radius.circular(4)),
      Paint()..color = accent.withValues(alpha: 0.92),
    );
    textPainter.paint(canvas, Offset(anchor.dx + 4, top + 1.5));
  }

  @override
  bool shouldRepaint(covariant RoadHazardOverlayPainter oldDelegate) {
    if (overlayMode != oldDelegate.overlayMode ||
        diagnosticsBanner != oldDelegate.diagnosticsBanner ||
        sourceSize != oldDelegate.sourceSize ||
        roadRoiBottomFraction != oldDelegate.roadRoiBottomFraction ||
        showRoiGuide != oldDelegate.showRoiGuide) {
      return true;
    }
    if (revision > 0 && oldDelegate.revision > 0) {
      return revision != oldDelegate.revision;
    }
    return trafficDetections.length != oldDelegate.trafficDetections.length ||
        trackedObjects.length != oldDelegate.trackedObjects.length ||
        roadDetections.length != oldDelegate.roadDetections.length ||
        trackedRoadHazards.length != oldDelegate.trackedRoadHazards.length ||
        !identical(trafficDetections, oldDelegate.trafficDetections) ||
        !identical(trackedObjects, oldDelegate.trackedObjects) ||
        !identical(roadDetections, oldDelegate.roadDetections) ||
        !identical(trackedRoadHazards, oldDelegate.trackedRoadHazards);
  }
}
