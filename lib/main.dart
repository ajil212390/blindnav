import 'dart:io';
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:camera/camera.dart';
import 'package:permission_handler/permission_handler.dart';
import 'services/tts_service.dart';
import 'services/vision_service.dart';
import 'services/emergency_service.dart';

List<CameraDescription> cameras = [];

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  
  try {
    cameras = await availableCameras();
  } catch (e) {
    print('Error getting cameras: $e');
  }
  
  runApp(const BlindNavApp());
}

class BlindNavApp extends StatelessWidget {
  const BlindNavApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Guide Vision',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: Colors.blue,
          brightness: Brightness.dark,
        ),
        useMaterial3: true,
      ),
      home: const BlindSafeHomeScreen(),
    );
  }
}

class BlindSafeHomeScreen extends StatefulWidget {
  const BlindSafeHomeScreen({super.key});

  @override
  State<BlindSafeHomeScreen> createState() => _BlindSafeHomeScreenState();
}

class _BlindSafeHomeScreenState extends State<BlindSafeHomeScreen> with WidgetsBindingObserver {
  CameraController? _cameraController;
  final TtsService _ttsService = TtsService();
  late final VisionService _visionService; // Initialized in initState
  late final EmergencyService _emergencyService; 
  
  bool _isInitialized = false;
  bool _isProcessing = false;
  bool _autoMode = false;
  Timer? _autoTimer;
  String _lastAnnouncement = "";

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    
    // Initialize services
    _visionService = VisionService();
    _emergencyService = EmergencyService(_ttsService);
    
    _initializeServices();
  }

  Future<void> _initializeServices() async {
    // 1. Camera Permissions
    final cameraStatus = await Permission.camera.request();
    if (!cameraStatus.isGranted) {
      _ttsService.speak("Camera permission denied. The app cannot see.");
      return;
    }

    // 2. Initialize TTS
    await _ttsService.initialize();
    _ttsService.speak("Vision Nav ready. Tap screen to detect. Long press for auto mode.");

    // 3. Initialize Vision
    await _visionService.loadModel();
    if (!_visionService.isModelLoaded) {
      _ttsService.speak("Warning. Visual model failed to load.");
    }
    
    // 4. Initialize Emergency Service
    await _emergencyService.initialize();
    _emergencyService.onSmsSent = () {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text("🆘 EMERGENCY ALERT SENT SUCCESSFULLY"),
            backgroundColor: Colors.red,
            behavior: SnackBarBehavior.floating,
            duration: Duration(seconds: 4),
          ),
        );
      }
    };

    if (_emergencyService.isConfigured && _emergencyService.isMonitoring == false) {
      _emergencyService.startMonitoring();
    }

    // 5. Setup Camera
    if (cameras.isNotEmpty) {
      await _initializeCamera(cameras.first);
    }
  }

  Future<void> _initializeCamera(CameraDescription camera) async {
    _cameraController = CameraController(
      camera,
      ResolutionPreset.medium,
      enableAudio: false,
      imageFormatGroup: ImageFormatGroup.yuv420,
    );

    try {
      await _cameraController!.initialize();
      if (mounted) setState(() => _isInitialized = true);
    } catch (e) {
      _ttsService.speak("Camera error.");
    }
  }

  /// ----------------------------------------------------------
  /// CORE LOGIC: IMAGE PROCESSING
  /// ----------------------------------------------------------

  Future<void> _performDetection() async {
    if (_isProcessing || _cameraController == null || !_cameraController!.value.isInitialized) return;
    
    _isProcessing = true;
    HapticFeedback.lightImpact(); // Tactile feedback that scan started

    try {
      await _cameraController!.setFlashMode(FlashMode.off);
      final XFile photo = await _cameraController!.takePicture();
      
      final detections = await _visionService.processImageFile(photo.path);
      
      // Cleanup image immediately
      try { await File(photo.path).delete(); } catch (_) {}

      // Analyze results
      String announcement = "";
      if (detections.isEmpty) {
        announcement = "Nothing clear in view.";
      } else {
        // Prioritize stairs/danger
        final danger = detections.firstWhere(
          (d) => d.isStaircase, 
          orElse: () => DetectedObject(label: "", confidence: 0, left:0, top:0, width:0, height:0, distanceMeters: 0)
        );

        if (danger.label.isNotEmpty) {
           HapticFeedback.heavyImpact(); // DANGER WARNING
           announcement = "Caution! ${danger.label} ${danger.locationLabel} at ${danger.distanceMeters.toStringAsFixed(1)} meters.";
        } else {
           // List top 3 items, provide direction for the closest one
           final bestMatch = detections.first;
           final topItemsLabel = detections.take(3).map((d) => d.label).toSet().join(', ');
           final dist = bestMatch.distanceMeters.toStringAsFixed(1);
           
           announcement = "$topItemsLabel. ${bestMatch.label} is ${bestMatch.locationLabel}, $dist meters away.";
        }

      }

      _lastAnnouncement = announcement;
      await _ttsService.speak(announcement, force: true);

    } catch (e) {
      print("Detection Error: $e");
    } finally {
      _isProcessing = false;
    }
  }

  /// ----------------------------------------------------------
  /// USER INTERACTION HANDLERS (GESTURES)
  /// ----------------------------------------------------------
  
  // Single Tap: Manual Detection
  void _onTap() {
    if (_autoMode) {
      _ttsService.speak("Pausing auto mode.");
      _toggleAutoMode(); // Turn it off
    } else {
      _performDetection();
    }
  }

  // Long Press: Toggle Auto-Nav Mode
  void _onLongPress() {
    HapticFeedback.mediumImpact();
    _toggleAutoMode();
  }

  void _toggleAutoMode() {
    setState(() => _autoMode = !_autoMode);
    
    if (_autoMode) {
      _ttsService.speak("Continuous navigation started.");
      _autoTimer = Timer.periodic(const Duration(seconds: 4), (_) => _performDetection());
    } else {
      _ttsService.speak("Navigation stopped.");
      _autoTimer?.cancel();
    }
  }

  // Double Tap: Repeat last valid announcement
  void _onDoubleTap() {
    if (_lastAnnouncement.isNotEmpty) {
      _ttsService.speak(_lastAnnouncement, force: true);
    } else {
      _ttsService.speak("No previous detection.");
    }
  }

  // Triple Tap: Emergency Settings (Accessibility-friendly "Hidden" menu)
  void _onTripleTap() {
    HapticFeedback.heavyImpact();
    _showEmergencyDialog();
  }

  /// ----------------------------------------------------------
  /// EMERGENCY CONFIGURATION UI
  /// ----------------------------------------------------------
  
  void _showEmergencyDialog() {
    final TextEditingController numberController = TextEditingController();
    
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: const Text("Emergency Setup"),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text("Enter a phone number to SMS when a fall is detected."),
            const SizedBox(height: 10),
            TextField(
              controller: numberController,
              keyboardType: TextInputType.phone,
              decoration: const InputDecoration(
                labelText: "Carer Number",
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                const Text("Drop Detection: "),
                Switch(
                  value: _emergencyService.isMonitoring, 
                  onChanged: (val) {
                     if (val) {
                       _emergencyService.startMonitoring();
                     } else {
                       _emergencyService.stopMonitoring();
                     }
                     setState((){});
                  }
                )
              ],
            )
          ],
        ),
        actions: [
          TextButton(
            onPressed: () { 
              Navigator.pop(ctx); 
            },
            child: const Text("Cancel"),
          ),
          ElevatedButton(
            onPressed: () {
              if (numberController.text.isNotEmpty) {
                _emergencyService.setEmergencyNumber(numberController.text);
                _emergencyService.startMonitoring();
                _ttsService.speak("Emergency contact saved and monitoring active.");
                Navigator.pop(ctx);
              }
            },
            child: const Text("Save & Activate"),
          )
        ],
      ),
    );
  }

  /// ----------------------------------------------------------
  /// APP LIFECYCLE
  /// ----------------------------------------------------------

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_cameraController == null || !_cameraController!.value.isInitialized) return;
    if (state == AppLifecycleState.inactive) {
      _cameraController?.dispose();
    } else if (state == AppLifecycleState.resumed) {
      if (cameras.isNotEmpty) _initializeCamera(cameras.first);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _cameraController?.dispose();
    _ttsService.dispose();
    _visionService.dispose();
    _emergencyService.stopMonitoring();
    _autoTimer?.cancel();
    super.dispose();
  }

  /// ----------------------------------------------------------
  /// MAIN UI BUILD (Full Screen Gestures)
  /// ----------------------------------------------------------
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: GestureDetector(
          behavior: HitTestBehavior.opaque, // Catch touches everywhere
          onTap: _onTap,
          onDoubleTap: _onDoubleTap,
          onLongPress: _onLongPress,
          onDoubleTapDown: (_) {}, // Consumes double tap logic
          child: Stack(
            fit: StackFit.expand,
            children: [
              // 1. Camera Preview (Dimmed for low vision / battery)
              if (_isInitialized && _cameraController != null)
                Opacity(
                  opacity: 0.6, // Dimmed
                  child: CameraPreview(_cameraController!),
                )
              else 
                const Center(child: CircularProgressIndicator()),

              // 2. High Contrast Overlay (Centered)
              Center(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    const Icon(Icons.touch_app, color: Colors.white, size: 80),
                    const SizedBox(height: 20),
                    Text(
                      _autoMode ? "AUTO MODE ACTIVE\nScanning..." : "TAP SCREEN\nto detect",
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 32,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(height: 40),
                    if (_emergencyService.isMonitoring)
                      const Chip(
                        label: Text("Fall Monitor ON"),
                        backgroundColor: Colors.redAccent,
                        avatar: Icon(Icons.shield, color: Colors.white),
                      )
                  ],
                ),
              ),

            ],
          ),
        ),
      ),
    );
  }
}



