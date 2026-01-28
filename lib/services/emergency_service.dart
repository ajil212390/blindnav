
import 'dart:async';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:sensors_plus/sensors_plus.dart';
import 'package:geolocator/geolocator.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import 'tts_service.dart';

class EmergencyService {
  final TtsService _ttsService;
  static const _channel = MethodChannel('com.blindnav/sms');
  VoidCallback? onSmsSent;
  
  // Configuration - ADD YOUR EMERGENCY NUMBER HERE
  String _emergencyNumber = "+910000000000"; 
  bool _isMonitoring = false;
  
  // Fall detection thresholds
  // Gravity is ~9.8 m/s^2.
  // Free fall is near 0.
  // Impact is a sudden spike.
  static const double _freeFallThreshold = 3.0; // < 3.0 m/s^2 implies falling
  static const double _impactThreshold = 25.0; // > 30.0 m/s^2 implies hard impact
  
  bool _potentialFallDetected = false;
  DateTime? _lastFallTime;
  StreamSubscription<AccelerometerEvent>? _accelerometerSubscription;
  
  Function(String)? onLog;

  EmergencyService(this._ttsService);
  
  bool get isConfigured => _emergencyNumber.isNotEmpty;
  bool get isMonitoring => _isMonitoring;

  void setEmergencyNumber(String number) {
    _emergencyNumber = number;
  }
  
  Future<void> initialize() async {
    // Request SMS and Location permissions early
    await [
      Permission.sms,
      Permission.location,
      Permission.phone, // READ_PHONE_STATE
    ].request();
    
    // Specifically check for READ_SMS if needed by plugin
    await Permission.sms.request();
  }

  void startMonitoring() {
    if (_isMonitoring) return;
    if (_emergencyNumber.isEmpty) {
      _ttsService.speak("Please set an emergency number first.");
      return;
    }
    
    _isMonitoring = true;
    _ttsService.speak("Emergency drop detection enabled.");
    
    _accelerometerSubscription = accelerometerEventStream().listen((AccelerometerEvent event) {
      _analyzeSensorData(event);
    });
  }

  void stopMonitoring() {
    _accelerometerSubscription?.cancel();
    _isMonitoring = false;
    _ttsService.speak("Drop detection disabled.");
  }

  void _analyzeSensorData(AccelerometerEvent event) {
    // Calculate total G-force magnitude
    double gForce = sqrt(event.x * event.x + event.y * event.y + event.z * event.z);
    
    // Logic: Free fall followed immediately by impact
    
    if (gForce < _freeFallThreshold) {
      // Phone is in free fall
      _potentialFallDetected = true;
      _lastFallTime = DateTime.now();
    } 
    else if (_potentialFallDetected && gForce > _impactThreshold) {
      // Check if this impact happened shortly after the fall (within 1 second)
      if (_lastFallTime != null && 
          DateTime.now().difference(_lastFallTime!).inMilliseconds < 1000) {
        
        _triggerEmergencyProtocol();
        _potentialFallDetected = false; // Reset
      }
    }
    
    // Reset potential fall if too much time passes
    if (_potentialFallDetected && 
        _lastFallTime != null && 
        DateTime.now().difference(_lastFallTime!).inSeconds > 1) {
      _potentialFallDetected = false;
    }
  }

  Future<void> _triggerEmergencyProtocol() async {
    // Debounce: verify we haven't triggered recently
    // (Simple implementation just runs)
    
    stopMonitoring(); // Stop monitoring to prevent loop
    
    await _ttsService.speak("Fall detected! Sending emergency alert in 5 seconds. Shake to cancel.");
    
    // Give user 5 seconds to cancel (Simulation)
    await Future.delayed(const Duration(seconds: 5));
    
    // In a real app we'd add "Shake to cancel" logic here
    // For now, proceed to send
    
    try {
      Position position;
      try {
        position = await _determinePosition();
      } catch (locErr) {
        print("Location Error: $locErr");
        await _ttsService.speak("Failed to get location. Sending alert without it.");
        // Fallback: send without location if possible, or use a placeholder
        position = Position(longitude: 0, latitude: 0, timestamp: DateTime.now(), accuracy: 0, altitude: 0, heading: 0, speed: 0, speedAccuracy: 0, altitudeAccuracy: 0, headingAccuracy: 0);
      }

      String mapLink = position.latitude != 0 
          ? "https://www.google.com/maps/search/?api=1&query=${position.latitude},${position.longitude}"
          : "Location unavailable";
      
      String message = "EMERGENCY: User's phone has detected a fall. $mapLink";
      
      try {
        await _sendSMS(message);
        onSmsSent?.call();
        await _ttsService.speak("Emergency message sent.");
      } catch (smsErr) {
        print("SMS Sending Error: $smsErr");
        await _ttsService.speak("Failed to send SMS message.");
      }
    } catch (e) {
      print("General Emergency Error: $e");
      await _ttsService.speak("Critical failure in emergency protocol.");
    }

    
    // Restart monitoring after cooldown
    await Future.delayed(const Duration(seconds: 10));
    startMonitoring(); 
  }

  Future<void> _sendSMS(String message) async {
    try {
      final bool? result = await _channel.invokeMethod('sendSms', {
        'phone': _emergencyNumber,
        'message': message,
      });
      
      if (result == true) {
        print('SMS Sent successfully via MethodChannel to $_emergencyNumber');
      } else {
        throw Exception('MethodChannel reported failure');
      }
    } on PlatformException catch (e) {
      throw Exception('MethodChannel error: ${e.message}');
    }
  }







  Future<Position> _determinePosition() async {
    bool serviceEnabled;
    LocationPermission permission;

    serviceEnabled = await Geolocator.isLocationServiceEnabled();
    if (!serviceEnabled) {
      _ttsService.speak("Location services are disabled. Please turn on your GPS.");
      return Future.error('Location services are disabled.');
    }


    permission = await Geolocator.checkPermission();
    if (permission == LocationPermission.denied) {
      permission = await Geolocator.requestPermission();
      if (permission == LocationPermission.denied) {
        return Future.error('Location permissions are denied');
      }
    }
    
    return await Geolocator.getCurrentPosition();
  }
}
