import 'dart:async';
import 'dart:convert';

import 'package:battery_plus/battery_plus.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter_background_service/flutter_background_service.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:geocoding/geocoding.dart';
import 'package:geolocator/geolocator.dart';
import 'package:safe_kids/app/api/services/app_service/shared_preferences.dart';
import 'package:workmanager/workmanager.dart';

import '../../../database/sqlite/location.dart';
import '../../../model/utility/model_battery.dart';
import '../../child/api_child.dart';
import '../../child/model_api_child.dart';

import 'package:shared_preferences/shared_preferences.dart';

class MovingHistoryLogger {
  static const String _logKey = 'moving_history_logs';

  static Future<List<Map<String, dynamic>>> _getLogs() async {
    final prefs = await SharedPreferences.getInstance();
    final logsString = prefs.getString(_logKey);
    if (logsString == null || logsString.isEmpty) return [];
    try {
      final List<dynamic> logsList = jsonDecode(logsString);
      return logsList.cast<Map<String, dynamic>>();
    } catch (_) {
      return [];
    }
  }

  static Future<void> _saveLogs(List<Map<String, dynamic>> logs) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_logKey, jsonEncode(logs));
  }

  static Future<void> logRequest({
    required String type,
    required double latitude,
    required double longitude,
    required DateTime timestamp,
    double? speed,
    Map<String, dynamic>? extra,
  }) async {
    try {
      final log = {
        'event': 'request',
        'type': type,
        'latitude': latitude,
        'longitude': longitude,
        'timestamp': timestamp.toIso8601String(),
        if (speed != null) 'speed': speed,
        if (extra != null) ...extra,
      };
      final logs = await _getLogs();
      logs.add(log);
      await _saveLogs(logs);
    } catch (e) {
      print('[ERROR] Failed to log request: $e');
    }
  }

  static Future<void> logResponse({
    required String type,
    required dynamic latitude,
    required dynamic longitude,
    required DateTime requestTimestamp,
    required DateTime responseTimestamp,
    dynamic response,
    dynamic speed,
    Map<String, dynamic>? extra,
  }) async {
    try {
      final log = {
        'event': 'response',
        'type': type,
        'latitude': latitude,
        'longitude': longitude,
        'requestTimestamp': requestTimestamp.toIso8601String(),
        'responseTimestamp': responseTimestamp.toIso8601String(),
        if (speed != null) 'speed': speed,
        'response': response,
        if (extra != null) ...extra,
      };
      final logs = await _getLogs();
      logs.add(log);
      await _saveLogs(logs);
    } catch (e) {
      print('[ERROR] Failed to log response: $e');
    }
  }

  static Future<List<Map<String, dynamic>>> getAllLogs() async {
    return await _getLogs();
  }

  static Future<void> clearLogs() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_logKey);
  }
}

class BackgroundLocationManager {
  final Connectivity _connectivity;
  Position? _lastSentPosition;
  DateTime? _lastSentTime;
  final double distanceThreshold;
  final Duration minUpdateInterval;
  Timer? _timeBasedUpdateTimer;

  BackgroundLocationManager({
    Connectivity? connectivity,
    this.distanceThreshold = 10,
    this.minUpdateInterval = const Duration(minutes: 30),
  }) : _connectivity = connectivity ?? Connectivity();

  Future<bool> handlePosition(Position currentPosition) async {
    bool hasInternet = await _checkInternet();

    bool shouldSend = false;
    String reason = '';

    if (_lastSentPosition == null) {
      shouldSend = true;
      reason = 'first_position';
    } else {
      final dist = Geolocator.distanceBetween(
        _lastSentPosition!.latitude,
        _lastSentPosition!.longitude,
        currentPosition.latitude,
        currentPosition.longitude,
      );
      final elapsed = currentPosition.timestamp != null &&
              _lastSentPosition!.timestamp != null
          ? currentPosition.timestamp!.difference(_lastSentPosition!.timestamp!)
          : DateTime.now().difference(_lastSentTime ?? DateTime.now());

      if (dist >= distanceThreshold) {
        shouldSend = true;
        reason = 'distance_threshold';
      } else if (elapsed >= minUpdateInterval) {
        shouldSend = true;
        reason = 'time_threshold';
      }
    }

    if (shouldSend) {
      final isParent = await SharedPreference().getParentOrChild();
      final double speedKmh = isParent
          ? 0
          : (_lastSentPosition != null
              ? calculateSpeed(currentPosition, _lastSentPosition!)
              : 0);

      if (speedKmh < 0) {
        _lastSentPosition = currentPosition;
        _lastSentTime = DateTime.now();
        return false;
      }

      if (!hasInternet) {
        await DbHelper.insertData(currentPosition, speed: speedKmh);
      } else {
        DateTime requestTime = currentPosition.timestamp ?? DateTime.now();
        DateTime responseTime = DateTime.now();
        dynamic response;
        try {
          response = await AuthChild().sendLocation(
            currentPosition.latitude,
            currentPosition.longitude,
            speed: speedKmh.toStringAsFixed(2),
            unit: "km/h",
          );
          responseTime = DateTime.now();
        } catch (e) {
          response = {'error': e.toString()};
          responseTime = DateTime.now();
        }
        await MovingHistoryLogger.logResponse(
          type: 'location',
          latitude: currentPosition.latitude,
          longitude: currentPosition.longitude,
          requestTimestamp: requestTime,
          responseTimestamp: responseTime,
          response: {
            'individual': response is Map && response.containsKey('individual')
                ? response['individual']?.data
                : null,
            'group': response is Map && response.containsKey('group')
                ? response['group']?.data
                : null,
          },
          speed: speedKmh,
          extra: {
            'trigger_reason': reason,
          },
        );

        final cachedEntries = await DbHelper.getAll();
        if (cachedEntries.isNotEmpty) {
          final status = await _connectivity.checkConnectivity();
          if (status != ConnectivityResult.none) {
            final cached = await Future.wait(cachedEntries.map((e) async {
              try {
                final placemarks =
                    await placemarkFromCoordinates(e['lat'], e['lng']);
                final address = placemarks.isNotEmpty
                    ? '${placemarks.first.street}, ${placemarks.first.subAdministrativeArea}, ${placemarks.first.administrativeArea}, ${placemarks.first.country}'
                    : 'Unknown';
                return {
                  'lat': e['lat'],
                  'lng': e['lng'],
                  'relativePosition': address,
                  'timestamp': DateTime.parse(e['timestamp'].toString())
                      .subtract(const Duration(hours: 7))
                      .toIso8601String(),
                  'speed': e['speed'].toString(),
                };
              } catch (_) {
                return {
                  'lat': e['lat'],
                  'lng': e['lng'],
                  'relativePosition': 'Unknown',
                  'timestamp': DateTime.parse(e['timestamp'].toString())
                      .subtract(const Duration(hours: 7))
                      .toIso8601String(),
                  'speed': e['speed'].toString(),
                };
              }
            }));

            DateTime requestTime = DateTime.now();
            dynamic responseCache;
            DateTime responseTime = DateTime.now();
            try {
              responseCache = await AuthChild().sendCacheLocation(cached);
              responseTime = DateTime.now();
            } catch (e) {
              responseCache = {'error': e.toString()};
              responseTime = DateTime.now();
            }

            List<double> latitudes = [];
            List<double> longitudes = [];
            List<double> speeds = [];
            List<String> addresses = [];
            List<String> timestamps = [];

            for (var e in cached) {
              latitudes.add(e['lat']);
              longitudes.add(e['lng']);
              speeds.add(double.tryParse(e['speed'] ?? '0') ?? 0);
              addresses.add(e['relativePosition'] ?? 'Unknown');
              timestamps.add(e['timestamp'] ?? '');
            }

            await MovingHistoryLogger.logResponse(
              type: 'cache_location',
              latitude: latitudes.isNotEmpty ? latitudes.first : 0.0,
              longitude: longitudes.isNotEmpty ? longitudes.first : 0.0,
              requestTimestamp: requestTime,
              responseTimestamp: responseTime,
              response: {
                'data': responseCache.data,
                'statusCode': responseCache.statusCode,
                'statusMessage': responseCache.statusMessage,
              },
              speed: speeds.isNotEmpty ? speeds.first : 0.0,
              extra: {
                'latitudes': latitudes,
                'longitudes': longitudes,
                'speeds': speeds,
                'relativePositions': addresses,
                'timestamps': timestamps,
              },
            );

            if (responseCache.statusCode == 200) {
              await DbHelper.deleteAll();
            }
          }
        }
      }

      _lastSentPosition = currentPosition;
      _lastSentTime = DateTime.now();
      return true;
    }
    return false;
  }

  double calculateSpeed(Position current, Position previous) {
    if (current.timestamp == null || previous.timestamp == null) return 0;
    final distance = Geolocator.distanceBetween(
      previous.latitude,
      previous.longitude,
      current.latitude,
      current.longitude,
    );
    final time = current.timestamp!.difference(previous.timestamp!).inSeconds;
    return time > 0 ? (distance / time) * 3.6 : 0;
  }

  Future<void> flushCachedData() async {
    final entries = await DbHelper.getAll();
    if (entries.isEmpty) return;

    final status = await _connectivity.checkConnectivity();
    if (status != ConnectivityResult.none) {
      final cached = await Future.wait(entries.map((e) async {
        try {
          final placemarks = await placemarkFromCoordinates(e['lat'], e['lng']);
          final address = placemarks.isNotEmpty
              ? '${placemarks.first.street}, ${placemarks.first.subAdministrativeArea}, ${placemarks.first.administrativeArea}, ${placemarks.first.country}'
              : 'Unknown';
          return {
            'lat': e['lat'],
            'lng': e['lng'],
            'relativePosition': address,
            'timestamp': DateTime.parse(e['timestamp'].toString())
                .subtract(const Duration(hours: 7))
                .toIso8601String(),
            'speed': e['speed'].toString(),
          };
        } catch (_) {
          return {
            'lat': e['lat'],
            'lng': e['lng'],
            'relativePosition': 'Unknown',
            'timestamp': DateTime.parse(e['timestamp'].toString())
                .subtract(const Duration(hours: 7))
                .toIso8601String(),
            'speed': e['speed'].toString(),
          };
        }
      }));

      DateTime requestTime = DateTime.now();
      dynamic response;
      DateTime responseTime = DateTime.now();
      try {
        response = await AuthChild().sendCacheLocation(cached);
        responseTime = DateTime.now();
      } catch (e) {
        response = {'error': e.toString()};
        responseTime = DateTime.now();
      }

      List<double> latitudes = [];
      List<double> longitudes = [];
      List<double> speeds = [];
      List<String> addresses = [];
      List<String> timestamps = [];

      for (var e in cached) {
        latitudes.add(e['lat']);
        longitudes.add(e['lng']);
        speeds.add(double.tryParse(e['speed'] ?? '0') ?? 0);
        addresses.add(e['relativePosition'] ?? 'Unknown');
        timestamps.add(e['timestamp'] ?? '');
      }

      await MovingHistoryLogger.logResponse(
        type: 'cache_location',
        latitude: latitudes.isNotEmpty ? latitudes.first : 0.0,
        longitude: longitudes.isNotEmpty ? longitudes.first : 0.0,
        requestTimestamp: requestTime,
        responseTimestamp: responseTime,
        response: {
          'data': response.data,
          'statusCode': response.statusCode,
          'statusMessage': response.statusMessage,
        },
        speed: speeds.isNotEmpty ? speeds.first : 0.0,
        extra: {
          'latitudes': latitudes,
          'longitudes': longitudes,
          'speeds': speeds,
          'relativePositions': addresses,
          'timestamps': timestamps,
        },
      );

      if (response.statusCode == 200) {
        await DbHelper.deleteAll();
      }
    }
  }

  Future<bool> _checkInternet() async {
    try {
      final result = await _connectivity.checkConnectivity();
      return result != ConnectivityResult.none;
    } catch (_) {
      return false;
    }
  }

  void dispose() {
    _timeBasedUpdateTimer?.cancel();
  }
}

String _batteryStateToString(BatteryState state) {
  switch (state) {
    case BatteryState.charging:
      return 'charging';
    case BatteryState.discharging:
      return 'discharging';
    case BatteryState.full:
      return 'full';
    default:
      return 'unknown';
  }
}

@pragma('vm:entry-point')
void onStart(ServiceInstance service) async {
  WidgetsFlutterBinding.ensureInitialized();
  await dotenv.load(fileName: ".env");

  final manager = BackgroundLocationManager();
  Position? lastPosition;

  await manager.flushCachedData();

  if (service is AndroidServiceInstance) {
    service.setForegroundNotificationInfo(
      title: "SafeKids đang chạy nền",
      content: "Đang theo dõi vị trí",
    );
    service.setAsForegroundService();
    service.on('stopService').listen((_) => service.stopSelf());
  }

  Connectivity().onConnectivityChanged.listen((status) async {
    if (status != ConnectivityResult.none) {
      await manager.flushCachedData();
    }
  });

  // Position stream với distance filter nhỏ hơn để capture nhiều vị trí hơn
  StreamSubscription<Position>? positionSub;
  positionSub = Geolocator.getPositionStream(
    locationSettings: const LocationSettings(
      accuracy: LocationAccuracy.high,
      distanceFilter: 5, // Giảm từ 10m xuống 5m để capture vị trí thường xuyên hơn
      timeLimit: null,
    ),
  ).listen((position) async {
    lastPosition = position;
    var updated = await manager.handlePosition(position);
  });

  // Timer để check theo time interval - sử dụng minUpdateInterval
  Timer.periodic(manager.minUpdateInterval, (_) async {
    if (lastPosition != null) {
      // Force update theo time interval bất kể distance
      await manager.handlePosition(lastPosition!);
    }
  });

  // Timer cho flush cached data - giữ nguyên 1 phút
  Timer.periodic(const Duration(minutes: 1), (_) async {
    await manager.flushCachedData();
  });

  final Battery _battery = Battery();
  Timer.periodic(const Duration(minutes: 3), (_) async {
    final isParent = await SharedPreference().getParentOrChild();
    if (!isParent) {
      final batteryLevel = await _battery.batteryLevel;
      final batteryState = await _battery.batteryState;

      final batteryInfo = BatteryInfo(
        percentage: batteryLevel,
        datetime: DateTime.now().toIso8601String(),
        state: _batteryStateToString(batteryState),
      );

      try {
        await BatteryRepository().sendBatteryCurrent(batteryInfo);
        await MovingHistoryLogger.logResponse(
          type: 'battery',
          latitude: 0,
          longitude: 0,
          requestTimestamp: DateTime.now(),
          responseTimestamp: DateTime.now(),
          response: 'success',
          extra: {
            'batteryLevel': batteryLevel,
            'batteryState': batteryState.toString(),
          },
        );
      } catch (e) {
        debugPrint("Battery info send failed: $e");
        await MovingHistoryLogger.logResponse(
          type: 'battery',
          latitude: 0,
          longitude: 0,
          requestTimestamp: DateTime.now(),
          responseTimestamp: DateTime.now(),
          response: {'error': e.toString()},
          extra: {
            'batteryLevel': batteryLevel,
            'batteryState': batteryState.toString(),
          },
        );
      }
    }
  });
}

@pragma('vm:entry-point')
void callbackDispatcher() {
  WidgetsFlutterBinding.ensureInitialized();
  Workmanager().executeTask((task, inputData) async {
    await dotenv.load(fileName: ".env");
    await startBackgroundService();
    final manager = BackgroundLocationManager();
    await manager.flushCachedData();
    return true;
  });
}

Future<void> startBackgroundService() async {
  final service = FlutterBackgroundService();
  await service.configure(
    androidConfiguration: AndroidConfiguration(
      onStart: onStart,
      autoStart: true,
      isForegroundMode: true,
    ),
    iosConfiguration: IosConfiguration(
      onForeground: onStart,
      autoStart: true,
    ),
  );
  await Workmanager().initialize(callbackDispatcher, isInDebugMode: true);
  await Workmanager().registerPeriodicTask(
    'nhiem-vu-cap-nhat-vi-tri',
    'cap-nhat-vi-tri-nen',
    frequency: const Duration(minutes: 15),
    initialDelay: const Duration(seconds: 10),
    backoffPolicy: BackoffPolicy.linear,
    backoffPolicyDelay: const Duration(minutes: 1),
    constraints: Constraints(
      networkType: NetworkType.connected,
      requiresBatteryNotLow: true,
      requiresCharging: false,
    ),
  );
}

Future<void> stopService() async {}