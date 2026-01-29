import 'dart:io';
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:camera/camera.dart';
import 'package:permission_handler/permission_handler.dart';
import 'services/tts_service.dart';
import 'services/vision_service.dart';
import 'services/emergency_service.dart';
import 'services/ocr_service.dart';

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
  late final OcrService _ocrService;
  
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
    _ocrService = OcrService(_ttsService);
    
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
    
    // Set up fall detection callback
    _emergencyService.setCountdownUpdateCallback(() {
      if (mounted) {
        setState(() {}); // Refresh UI to update countdown
        
        // Show fall alert dialog if not already shown
        if (_emergencyService.isAlertActive && _fallAlertDialogContext == null) {
          _showFallAlertDialog();
        }
      }
    });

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
    
    // Don't perform detection if fall alert is active
    if (_emergencyService.isAlertActive) return;
    
    _isProcessing = true;
    HapticFeedback.lightImpact(); // Tactile feedback that scan started

    try {
      await _cameraController!.setFlashMode(FlashMode.off);
      final XFile photo = await _cameraController!.takePicture();
      
      final detections = await _visionService.processImageFile(photo.path);
      
      // Cleanup image logic - removing explicit delete here, handled at end
      // try { await File(photo.path).delete(); } catch (_) {}

      // Analyze results
      String announcement = "";
      bool shouldReadText = false;
      
      if (detections.isEmpty) {
        announcement = "Pathway clear."; // Updated to say "Pathway clear" if nothing detected
      } else {
        // Prioritize stairs with step count
        final staircase = detections.firstWhere(
          (d) => d.isStaircase, 
          orElse: () => DetectedObject(label: "", confidence: 0, left:0, top:0, width:0, height:0, distanceMeters: 0)
        );
        
        // Check for doors
        final door = detections.firstWhere(
          (d) => d.isDoor, 
          orElse: () => DetectedObject(label: "", confidence: 0, left:0, top:0, width:0, height:0, distanceMeters: 0)
        );
        
        // Check for signs/text
        final sign = detections.firstWhere(
            (d) => d.label.toLowerCase().contains('sign') || d.label.toLowerCase().contains('text'),
            orElse: () => DetectedObject(label: "", confidence: 0, left:0, top:0, width:0, height:0, distanceMeters: 0)
        );

        if (staircase.label.isNotEmpty) {
           HapticFeedback.heavyImpact(); // DANGER WARNING
           String stepInfo = staircase.stepCount > 0 
               ? " with approximately ${staircase.stepCount} steps"
               : "";
           announcement = "Caution! Staircase detected ${staircase.locationLabel} at ${staircase.distanceMeters.toStringAsFixed(1)} meters$stepInfo.";
        } else if (door.label.isNotEmpty) {
           // Announce door with open/close status
           String doorStatus = door.isDoorOpen ? "open" : "closed";
           announcement = "${door.label} detected ${door.locationLabel} at ${door.distanceMeters.toStringAsFixed(1)} meters. The door appears to be $doorStatus.";
        } else if (sign.label.isNotEmpty) {
           announcement = "Sign board detected. Reading text...";
           shouldReadText = true;
        } else {
            // Provide detail for top 5 objects
            final itemsToShow = detections.take(5).toList();
            final details = itemsToShow.map((d) {
              String extra = "";
              if (d.isStaircase && d.stepCount > 0) {
                extra = " with ${d.stepCount} steps";
              } else if (d.isDoor) {
                extra = d.isDoorOpen ? " (open)" : " (closed)";
              }
              return "${d.label}$extra is ${d.locationLabel}, ${d.distanceMeters.toStringAsFixed(1)} meters away";
            }).toList();
            
            announcement = "There is a ${details.join('. Next, ')}.";
        }
      }

      // Speak the announcement if available
      if (announcement.isNotEmpty) {
        // Don't interrupt if we are about to do OCR which will also speak
        if (shouldReadText) {
           await _ttsService.speak(announcement); // Say "Reading text..."
        } else {
           _ttsService.speak(announcement); 
           _lastAnnouncement = announcement;
        }
      }

      // Cleanup image immediately if not needed for OCR
      if (!shouldReadText) {
         try { await File(photo.path).delete(); } catch (_) {}
      } else {
         // Perform OCR
         await _ocrService.processImageForText(photo.path);
         // Then clean up
         try { await File(photo.path).delete(); } catch (_) {}
      }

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
    HapticFeedback.lightImpact(); // Haptic for tap
    if (_autoMode) {
      _ttsService.speak("Pausing auto mode.");
      _toggleAutoMode(); // Turn it off
    } else {
      _performDetection();
    }
  }

  // Long Press: Toggle Auto-Nav Mode
  void _onLongPress() {
    HapticFeedback.heavyImpact(); // Haptic for long press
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

  // Double Tap: Cancel fall alert OR repeat last announcement
  void _onDoubleTap() {
    // If fall alert is active, cancel it
    if (_emergencyService.isAlertActive) {
      _emergencyService.cancelFallAlert();
      _dismissFallAlertDialog();
      return;
    }
    
    // Otherwise, repeat last announcement
    if (_lastAnnouncement.isNotEmpty) {
      _ttsService.speak(_lastAnnouncement, force: true);
    } else {
      _ttsService.speak("No previous detection.");
    }
  }
  
  // Dismiss the fall alert dialog if shown
  void _dismissFallAlertDialog() {
    if (_fallAlertDialogContext != null && Navigator.canPop(_fallAlertDialogContext!)) {
      _isDialogMounted = false;
      Navigator.of(_fallAlertDialogContext!).pop();
      _fallAlertDialogContext = null;
    }
  }
  
  // Context for fall alert dialog
  BuildContext? _fallAlertDialogContext;
  bool _isDialogMounted = false;
  
  /// Show the fall alert dialog with countdown
  void _showFallAlertDialog() {
    if (!mounted || _fallAlertDialogContext != null) return;
    
    _isDialogMounted = true;
    
    showDialog(
      context: context,
      barrierDismissible: false,
      barrierColor: Colors.red.withValues(alpha: 0.3),
      builder: (dialogContext) {
        _fallAlertDialogContext = dialogContext;
        return StatefulBuilder(
          builder: (context, setDialogState) {
            // Update dialog state when countdown changes
            _emergencyService.setCountdownUpdateCallback(() {
              if (mounted && _isDialogMounted) {
                setDialogState(() {});
                setState(() {}); // Also update main UI
                
                // Auto-dismiss when alert is cancelled or countdown reaches 0
                if (!_emergencyService.isAlertActive && _fallAlertDialogContext != null) {
                  _isDialogMounted = false;
                  Navigator.of(_fallAlertDialogContext!).pop();
                  _fallAlertDialogContext = null;
                }
              }
            });
            
            return PopScope(
              canPop: false, // Prevent back button dismiss
              child: GestureDetector(
                onDoubleTap: () {
                  _isDialogMounted = false;
                  _emergencyService.cancelFallAlert();
                  Navigator.of(dialogContext).pop();
                  _fallAlertDialogContext = null;
                },
                child: AlertDialog(
                  backgroundColor: Colors.red.shade900,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(20),
                    side: const BorderSide(color: Colors.white, width: 3),
                  ),
                  title: const Row(
                    children: [
                      Icon(Icons.warning_amber_rounded, color: Colors.yellow, size: 40),
                      SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          "FALL DETECTED",
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: 24,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                    ],
                  ),
                  content: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Text(
                        "Emergency alert will be sent in",
                        style: TextStyle(color: Colors.white, fontSize: 18),
                        textAlign: TextAlign.center,
                      ),
                      const SizedBox(height: 15),
                      Container(
                        width: 100,
                        height: 100,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          border: Border.all(color: Colors.white, width: 4),
                          color: Colors.red.shade800,
                        ),
                        child: Center(
                          child: Text(
                            "${_emergencyService.remainingSeconds}",
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 48,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: 15),
                      const Text(
                        "seconds",
                        style: TextStyle(color: Colors.white, fontSize: 18),
                      ),
                      const SizedBox(height: 25),
                      Container(
                        padding: const EdgeInsets.all(15),
                        decoration: BoxDecoration(
                          color: Colors.black54,
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: const Column(
                          children: [
                            Icon(Icons.touch_app, color: Colors.white, size: 40),
                            SizedBox(height: 10),
                            Text(
                              "DOUBLE TAP ANYWHERE\nTO CANCEL",
                              style: TextStyle(
                                color: Colors.white,
                                fontSize: 20,
                                fontWeight: FontWeight.bold,
                              ),
                              textAlign: TextAlign.center,
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    ).then((_) {
      _isDialogMounted = false;
      _fallAlertDialogContext = null;
    });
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
      builder: (ctx) => StatefulBuilder(
        builder: (context, setDialogState) {
          return AlertDialog(
            title: const Text("Emergency Setup"),
            content: SizedBox(
               width: double.maxFinite,
               child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text("These contacts will receive alerts for Falls or Shakes."),
                  const SizedBox(height: 15),
                  
                  // List of existing numbers
                  if (_emergencyService.emergencyNumbers.isNotEmpty) ...[
                     const Text("Saved Contacts:", style: TextStyle(fontWeight: FontWeight.bold)),
                     const SizedBox(height: 5),
                     Container(
                       height: 120,
                       decoration: BoxDecoration(
                         border: Border.all(color: Colors.white24), 
                         borderRadius: BorderRadius.circular(4)
                       ),
                       child: ListView.builder(
                         shrinkWrap: true,
                         itemCount: _emergencyService.emergencyNumbers.length,
                         itemBuilder: (c, i) {
                           final num = _emergencyService.emergencyNumbers[i];
                           return ListTile(
                             dense: true,
                             title: Text(num, style: const TextStyle(fontSize: 16)),
                             trailing: IconButton(
                               icon: const Icon(Icons.delete, color: Colors.redAccent),
                               onPressed: () async {
                                 await _emergencyService.removeEmergencyNumber(num);
                                 setDialogState((){});
                                 setState((){});
                                 _ttsService.speak("Contact removed.");
                               }
                             ),
                           );
                         }
                       ),
                     ),
                     const SizedBox(height: 15),
                  ],

                  // Add new number
                  TextField(
                    controller: numberController,
                    keyboardType: TextInputType.phone,
                    style: const TextStyle(fontSize: 18),
                    decoration: InputDecoration(
                      labelText: "Add Phone Number",
                      hintText: "+91...",
                      border: const OutlineInputBorder(),
                      suffixIcon: IconButton(
                        icon: const Icon(Icons.add_circle, color: Colors.greenAccent),
                        onPressed: () async {
                           final newNum = numberController.text.trim();
                           if (newNum.isNotEmpty) {
                             await _emergencyService.addEmergencyNumber(newNum);
                             numberController.clear();
                             setDialogState((){});
                             setState((){});
                             _ttsService.speak("Number added.");
                           } else {
                             _ttsService.speak("Enter a number first.");
                           }
                        }
                      ),
                    ),
                  ),
                  
                  const SizedBox(height: 15),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text("Active Monitoring:", style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
                      Switch(
                        value: _emergencyService.isMonitoring, 
                        activeColor: Colors.redAccent,
                        onChanged: (val) {
                           if (val) {
                             _emergencyService.startMonitoring();
                           } else {
                             _emergencyService.stopMonitoring();
                           }
                           setDialogState((){});
                           setState((){});
                        }
                      )
                    ],
                  )
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text("CLOSE"),
              ),
            ],
          );
        }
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

              // 3. Settings Button (Top Right)
              Positioned(
                top: 10,
                right: 10,
                child: IconButton(
                  icon: const Icon(Icons.settings, color: Colors.white, size: 30),
                  onPressed: _showEmergencyDialog,
                  tooltip: "Emergency Settings",
                ),
              ),

            ],
          ),
        ),
      ),

    );
  }
}



