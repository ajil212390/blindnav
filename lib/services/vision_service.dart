import 'dart:io';
import 'dart:typed_data';
import 'dart:ui';
import 'package:flutter/services.dart';
import 'package:camera/camera.dart';
import 'package:flutter_vision/flutter_vision.dart';
import 'package:image/image.dart' as img;
import 'package:google_mlkit_image_labeling/google_mlkit_image_labeling.dart';

/// Represents a detected object
class DetectedObject {
  final String label;
  final double confidence;
  final double left;
  final double top;
  final double width;
  final double height;
  final double distanceMeters;
  final int stepCount;

  DetectedObject({
    required this.label,
    required this.confidence,
    required this.left,
    required this.top,
    required this.width,
    required this.height,
    required this.distanceMeters,
    this.stepCount = 0,
  });

  bool get isStaircase => label.toLowerCase().contains('stair');

  /// Returns if the object is Left, Right, or Center
  String get locationLabel {
    // Horizontal center of the bounding box
    final centerX = left + (width / 2);
    
    if (centerX < 0.35) return "on the left";
    if (centerX > 0.65) return "on the right";
    return "at center";
  }
}

/// Vision service using YOLOv8 via flutter_vision and ML Kit Image Labeling
class VisionService {
  late FlutterVision _vision;
  late ImageLabeler _imageLabeler;
  bool _isModelLoaded = false;
  bool _isLabelerLoaded = false;

  // Distance history for smoothing
  final Map<String, List<double>> _distanceHistory = {};
  static const int _historySize = 5;

  // Known object heights for distance estimation (in meters)
  static const Map<String, double> _knownHeightMap = {
    'person': 1.70,
    'chair': 0.85,
    'door': 2.10,
    'laptop': 0.25,
    'cell phone': 0.15,
    'bottle': 0.25,
    'cup': 0.12,
    'book': 0.25,
    'remote': 0.15,
    'keyboard': 0.05,
    'mouse': 0.04,
    'tv': 0.60,
    'monitor': 0.40,
    'table': 0.75,
    'couch': 0.85,
    'bed': 0.50,
    'plant': 0.40,
    'clock': 0.30,
    'vase': 0.25,
    'scissors': 0.20,
    'toy': 0.20,
    'food': 0.10,
    'home good': 0.20,
    'fashion good': 0.30,
  };

  static const double _focalLength = 800.0;

  VisionService() {
    _vision = FlutterVision();
    // Initialize ML Kit Image Labeler with default options (base model)
    final options = ImageLabelerOptions(confidenceThreshold: 0.5);
    _imageLabeler = ImageLabeler(options: options);
    _isLabelerLoaded = true;
  }

  Future<void> loadModel() async {
    if (_isModelLoaded) return;
    
    try {
      // Load standard YOLOv8n TFLite model
      // Ensure assets/models/yolov8n.tflite and assets/models/labels.txt exist
      await _vision.loadYoloModel(
        modelPath: 'assets/models/yolov8n.tflite',
        labels: 'assets/models/labels.txt',
        modelVersion: "yolov8",
        quantization: false,
        numThreads: 2,
        useGpu: false,
      );
      
      _isModelLoaded = true;
      print('YOLOv8 Model loaded successfully via flutter_vision');
    } catch (e) {
      print('Failed to load YOLOv8 model: $e');
      _isModelLoaded = false;
    }
  }

  /// Process image from file path using YOLOv8 and ML Kit Image Labeling
  Future<List<DetectedObject>> processImageFile(String filePath) async {
    if (!_isModelLoaded) await loadModel();
    // Default empty list if models fail
    if (!_isModelLoaded && !_isLabelerLoaded) return [];

    try {
      final File imageFile = File(filePath);
      final Uint8List imageBytes = await imageFile.readAsBytes();
      
      // Decode image to get dimensions for normalization
      final codec = await instantiateImageCodec(imageBytes);
      final frameInfo = await codec.getNextFrame();
      final imageWidth = frameInfo.image.width.toDouble();
      final imageHeight = frameInfo.image.height.toDouble();

      final detections = <DetectedObject>[];

      // --- ML Kit Image Labeling (for Stairs, Glasses, etc.) ---
      try {
        final inputImage = InputImage.fromFilePath(filePath);
        final labels = await _imageLabeler.processImage(inputImage);
        
        for (final label in labels) {
          final text = label.label.toLowerCase();
          // Filter for specific targets missing in YOLO
          if (text.contains('stair') || 
              text.contains('glasses') || 
              text.contains('sunglasses') || 
              text.contains('spectacles')) {
            
            // Image Labeling doesn't provide bounding boxes, so we create a 
            // "Notification" style detection covering the center area to ensure it's noticed.
            detections.add(DetectedObject(
              label: label.label, // Keep original casing
              confidence: label.confidence,
              left: 0.1, // Near full screen coverage logic to pass filters
              top: 0.1,
              width: 0.8,
              height: 0.8,
              distanceMeters: 2.0, // Best guess for "in view"
              stepCount: 0,
            ));
          }
        }
      } catch (e) {
        print("ML Kit Labeling error: $e");
      }

      // --- YOLOv8 Inference ---
      if (_isModelLoaded) {
        final results = await _vision.yoloOnImage(
          bytesList: imageBytes,
          imageHeight: frameInfo.image.height,
          imageWidth: frameInfo.image.width,
          iouThreshold: 0.4,
          confThreshold: 0.4,
          classThreshold: 0.4,
        );
        
        img.Image? decodedImage;
        bool imageDecoded = false;

        for (final result in results) {
          // Result format: {box: [x1, y1, x2, y2, conf], tag: "label"}
          final box = result["box"]; 
          if (box == null) continue;

          // Parse coordinates
          final double x1 = (box[0] as num).toDouble();
          final double y1 = (box[1] as num).toDouble();
          final double x2 = (box[2] as num).toDouble();
          final double y2 = (box[3] as num).toDouble();
          
          final width = x2 - x1;
          final height = y2 - y1;

          String label = result["tag"].toString();

          // Traffic Light Color Detection
          if (label == 'traffic light') {
            if (!imageDecoded) {
              decodedImage = img.decodeImage(imageBytes);
              imageDecoded = true;
            }
            if (decodedImage != null) {
              final color = _detectTrafficLightColor(decodedImage!, x1, y1, width, height);
              if (color != null) {
                label = 'Traffic Light ($color)';
              }
            }
          }
          
          // Extract confidence if available (usually 5th element in box array)
          double confidence = 0.5;
          if (box is List && box.length > 4) {
            confidence = (box[4] as num).toDouble();
          } else if (result.containsKey("conf")) {
             confidence = (result["conf"] as num).toDouble();
          }

          final normalizedLeft = x1 / imageWidth;
          final normalizedTop = y1 / imageHeight;
          final normalizedWidth = width / imageWidth;
          final normalizedHeight = height / imageHeight;

          // Skip invalid detections
          if (normalizedWidth <= 0 || normalizedHeight <= 0) continue;

          detections.add(DetectedObject(
            label: label,
            confidence: confidence,
            left: normalizedLeft.clamp(0.0, 1.0),
            top: normalizedTop.clamp(0.0, 1.0),
            width: normalizedWidth.clamp(0.0, 1.0),
            height: normalizedHeight.clamp(0.0, 1.0),
            distanceMeters: _estimateDistance(normalizedHeight, imageHeight, label),
            stepCount: 0,
          ));
        }
      }

      detections.sort((a, b) => b.confidence.compareTo(a.confidence));
      return detections;
    } catch (e) {
      print('Detection error: $e');
      return [];
    }
  }

  /// Detect traffic light color based on image analysis of the bounding box
  String? _detectTrafficLightColor(img.Image image, double x, double y, double w, double h) {
    try {
      int ix = x.toInt().clamp(0, image.width - 1);
      int iy = y.toInt().clamp(0, image.height - 1);
      int iw = w.toInt().clamp(1, image.width - ix);
      int ih = h.toInt().clamp(1, image.height - iy);

      // Crop the traffic light region
      final crop = img.copyCrop(image, x: ix, y: iy, width: iw, height: ih);

      int redScore = 0;
      int greenScore = 0;
      int yellowScore = 0;

      for (final pixel in crop) {
        // v4 pixel access
        num r = pixel.r;
        num g = pixel.g;
        num b = pixel.b;

        // Skip dark pixels
        if (r < 100 && g < 100 && b < 100) continue;

        // Simple heuristic for bright colors
        if (r > g + 40 && r > b + 40) {
          redScore++;
        } else if (g > r + 20 && g > b + 20) {
          greenScore++;
        } else if (r > 150 && g > 150 && b < 100) {
          yellowScore++;
        }
      }

      if (redScore > greenScore && redScore > yellowScore && redScore > 5) return "Red";
      if (greenScore > redScore && greenScore > yellowScore && greenScore > 5) return "Green";
      if (yellowScore > redScore && yellowScore > greenScore && yellowScore > 5) return "Yellow";

      return null;
    } catch (e) {
      print("Error detecting color: $e");
      return null;
    }
  }

  /// Placeholder for stream processing compatibility
  Future<List<DetectedObject>> processFrame(CameraImage image, int sensorOrientation) async {
    // Stream processing not implemented heavily to avoid blocking UI with YOLO
    // Use processImageFile instead for snapshot-based detection
    return [];
  }

  /// Estimate distance using pinhole camera model
  double _estimateDistance(double normalizedHeight, double imageHeight, String label) {
    final knownHeight = _knownHeightMap[label.toLowerCase()] ?? 0.5;
    final pixelHeight = normalizedHeight * imageHeight;
    
    if (pixelHeight <= 0) return 5.0;
    
    final rawDistance = (knownHeight * _focalLength) / pixelHeight;
    final clampedDistance = rawDistance.clamp(0.3, 20.0);
    
    return _getSmoothedDistance(label, clampedDistance);
  }

  /// Smooth distance readings to prevent flickering
  double _getSmoothedDistance(String label, double newReading) {
    if (!_distanceHistory.containsKey(label)) {
      _distanceHistory[label] = [];
    }
    final history = _distanceHistory[label]!;
    history.add(newReading);
    if (history.length > _historySize) history.removeAt(0);
    return history.reduce((a, b) => a + b) / history.length;
  }

  bool get isModelLoaded => _isModelLoaded;

  void dispose() {
    _vision.closeYoloModel();
  }
}
