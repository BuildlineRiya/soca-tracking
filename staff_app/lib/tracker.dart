import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:geocoding/geocoding.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

final sb = Supabase.instance.client;
final notifier = FlutterLocalNotificationsPlugin();

/// Known place (warehouse / room) from the database.
class Place {
  final String id, name, type;
  final double lat, lng, radius;
  final String? dayName;
  final String? roomAfter; // "18:00:00"
  Place(this.id, this.name, this.type, this.lat, this.lng, this.radius, this.dayName, this.roomAfter);
}

class Profile {
  final String staffId, name, role, startMode;
  final String dutyStart; // "08:30:00"
  final List<String> territories;
  final String? roomId;
  Profile(this.staffId, this.name, this.role, this.startMode, this.dutyStart, this.territories, this.roomId);
}

/// All automatic tracking logic. Runs while the app's foreground service is alive.
class Tracker {
  Tracker._();
  static final Tracker I = Tracker._();

  Profile? me;
  List<Place> places = [];
  int stopMinSalesman = 5, stopMinDriver = 15;
  StreamSubscription<Position>? _sub;
  Timer? _minuteTimer;
  late SharedPreferences _p;
  final status = StreamController<String>.broadcast();
  String lastStatus = 'Starting…';

  // ---------- persisted day state ----------
  String get _today => DateTime.now().toIso8601String().substring(0, 10);
  double get dayKm => _p.getDouble('dayKm') ?? 0;
  String? get insideId => _p.getString('inside');
  bool get roomReached => _p.getBool('roomReached') ?? false;
  bool get started => _p.getBool('started') ?? false;
  bool get tripActive => _p.getBool('trip') ?? false;

  bool get isSunday => DateTime.now().weekday == DateTime.sunday;
  bool get offDuty => isSunday || roomReached;

  Future<void> start(Profile p) async {
    me = p;
    _p = await SharedPreferences.getInstance();
    _newDayCheck();
    await _loadPlaces();
    await _initNotifications();

    final settings = AndroidSettings(
      accuracy: LocationAccuracy.high,
      distanceFilter: 25,
      intervalDuration: const Duration(seconds: 30),
      foregroundNotificationConfig: const ForegroundNotificationConfig(
        notificationTitle: 'Soca Tracking',
        notificationText: 'Duty tracking is on',
        enableWakeLock: true,
        setOngoing: true,
      ),
    );
    await _sub?.cancel();
    _sub = Geolocator.getPositionStream(locationSettings: settings).listen(_onPos, onError: (e) => _say('GPS error: $e'));
    _minuteTimer?.cancel();
    _minuteTimer = Timer.periodic(const Duration(minutes: 1), (_) => _minuteCheck());
    _say('Tracking on');
  }

  void _say(String s) { lastStatus = s; status.add(s); }

  void _newDayCheck() {
    if (_p.getString('day') != _today) {
      for (final k in ['dayKm', 'roomReached', 'started', 'timeIn', 'timeOut', 'remStart', 'remOut', 'emirate']) { _p.remove(k); }
      _p.setString('day', _today);
    }
  }

  Future<void> _loadPlaces() async {
    final rows = await sb.from('locations').select('id,name,type,lat,lng,radius_m,day_name,room_after').eq('active', true);
    places = (rows as List).map((r) => Place(r['id'], r['name'], r['type'], (r['lat'] as num).toDouble(),
        (r['lng'] as num).toDouble(), (r['radius_m'] as num).toDouble(), r['day_name'], r['room_after'])).toList();
    final s = await sb.from('settings').select('stop_min_salesman,stop_min_driver').single();
    stopMinSalesman = s['stop_min_salesman'] ?? 5;
    stopMinDriver = s['stop_min_driver'] ?? 15;
  }

  Future<void> _initNotifications() async {
    const init = InitializationSettings(android: AndroidInitializationSettings('@mipmap/ic_launcher'));
    await notifier.initialize(init);
  }

  Future<void> notify(int id, String title, String body) async {
    const d = NotificationDetails(android: AndroidNotificationDetails('soca_rem', 'Reminders', importance: Importance.high, priority: Priority.high));
    await notifier.show(id, title, body, d);
  }

  Future<void> log(String kind, {String? locationId, Position? pos, Map<String, dynamic> extra = const {}}) async {
    if (me == null) return;
    final row = {
      'staff_id': me!.staffId,
      'kind': kind,
      'location_id': locationId,
      'lat': pos?.latitude,
      'lng': pos?.longitude,
      'day_km': double.parse(dayKm.toStringAsFixed(2)),
      'off_duty': offDuty,
      ...extra,
    };
    try {
      await sb.from('events').insert(row);
    } catch (e) {
      // keep for retry when back online
      final q = _p.getStringList('queue') ?? [];
      row['occurred_at'] = DateTime.now().toUtc().toIso8601String();
      q.add(jsonEncode(row));
      await _p.setStringList('queue', q);
    }
  }

  Future<void> _flushQueue() async {
    final q = _p.getStringList('queue') ?? [];
    if (q.isEmpty) return;
    try {
      await sb.from('events').insert(q.map((e) => jsonDecode(e)).toList());
      await _p.setStringList('queue', []);
    } catch (_) {}
  }

  // ---------- main loop ----------
  DateTime _lastLive = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastGeo = DateTime.fromMillisecondsSinceEpoch(0);
  Position? _last;
  double _kmSinceGeo = 0;

  Future<void> _onPos(Position pos) async {
    _newDayCheck();
    if (pos.accuracy > 60) return;
    if (_last != null) {
      final d = Geolocator.distanceBetween(_last!.latitude, _last!.longitude, pos.latitude, pos.longitude) / 1000;
      if (d < 5) { // ignore GPS jumps
        await _p.setDouble('dayKm', dayKm + d);
        _kmSinceGeo += d;
        if (tripActive) await _p.setDouble('tripKm', (_p.getDouble('tripKm') ?? 0) + d);
      }
    }
    _last = pos;

    if (DateTime.now().difference(_lastLive).inSeconds > 60) {
      _lastLive = DateTime.now();
      try {
        await sb.from('live_positions').upsert({
          'staff_id': me!.staffId, 'lat': pos.latitude, 'lng': pos.longitude,
          'accuracy_m': pos.accuracy, 'updated_at': DateTime.now().toUtc().toIso8601String(),
        });
        await _flushQueue();
      } catch (_) {}
    }

    await _geofence(pos);
    await _stops(pos);
    if (!offDuty && (DateTime.now().difference(_lastGeo).inMinutes >= 3 || _kmSinceGeo > 2)) {
      _lastGeo = DateTime.now(); _kmSinceGeo = 0;
      await _emirate(pos);
    }
    _say('Updated ${Clock.now()} • ${dayKm.toStringAsFixed(1)} km today');
  }

  Place? _placeAt(Position pos) {
    for (final pl in places) {
      if (Geolocator.distanceBetween(pl.lat, pl.lng, pos.latitude, pos.longitude) <= pl.radius) return pl;
    }
    return null;
  }

  bool _isRoomNow(Place pl) {
    if (pl.type != 'room') return false;
    if (pl.roomAfter == null) return true;
    final now = DateTime.now();
    final parts = pl.roomAfter!.split(':');
    return now.hour * 60 + now.minute >= int.parse(parts[0]) * 60 + int.parse(parts[1]);
  }

  Future<void> _geofence(Position pos) async {
    final here = _placeAt(pos);
    final wasId = insideId;
    if (here?.id == wasId) return;

    // left a place
    if (wasId != null) {
      final was = places.where((p) => p.id == wasId).firstOrNull;
      await _p.remove('inside');
      if (was != null) {
        final isMyRoom = was.id == me!.roomId;
        if (isMyRoom && offDuty && !tripActive) {
          await _p.setBool('trip', true);
          await _p.setDouble('tripKm', 0);
          await log('trip_start', locationId: was.id, pos: pos);
        } else {
          await log('leave', locationId: was.id, pos: pos);
          if (isMyRoom && !started && !isSunday && me!.startMode == 'room_leave') await _p.setBool('started', true);
        }
      }
    }
    // entered a place
    if (here != null) {
      await _p.setString('inside', here.id);
      final isMyRoom = here.id == me!.roomId;
      if (isMyRoom && tripActive) {
        await log('trip_end', locationId: here.id, pos: pos, extra: {'distance_km': double.parse((_p.getDouble('tripKm') ?? 0).toStringAsFixed(2))});
        await _p.setBool('trip', false);
        return;
      }
      await log('arrive', locationId: here.id, pos: pos);
      if (here.type == 'warehouse' && me!.startMode == 'warehouse_arrive') await _p.setBool('started', true);
      if (isMyRoom && _isRoomNow(here) && !isSunday) {
        await _p.setBool('roomReached', true);
        if (!(_p.getBool('timeOut') ?? false)) {
          await notify(2, 'Room-il ethi', 'Ningal room-il ethi. Time OUT idaan marakkalle.');
        }
      }
    }
  }

  // ---------- stop detection ----------
  Future<void> _stops(Position pos) async {
    if (insideId != null) { await _endStop(pos); return; } // known places are handled by geofence
    final aLat = _p.getDouble('stopLat'), aLng = _p.getDouble('stopLng');
    if (aLat == null || aLng == null) { await _anchor(pos); return; }
    final dist = Geolocator.distanceBetween(aLat, aLng, pos.latitude, pos.longitude);
    final since = DateTime.parse(_p.getString('stopSince')!);
    final mins = DateTime.now().difference(since).inMinutes;
    final need = me!.role == 'driver' ? stopMinDriver : stopMinSalesman;
    final started = _p.getBool('stopOn') ?? false;

    if (dist > 100) {
      if (started) await _endStop(pos); else await _anchor(pos);
      return;
    }
    if (!started && mins >= need) {
      final info = await _whatIsHere(aLat, aLng);
      await _p.setBool('stopOn', true);
      await _p.setString('stopName', info['name']!);
      await _p.setString('stopType', info['type']!);
      await _p.setString('stopEmirate', info['emirate'] ?? '');
      await log('stop_start', pos: pos, extra: {'place_name': info['name'], 'place_type': info['type'], 'emirate': info['emirate']});
    }
  }

  Future<void> _anchor(Position pos) async {
    await _p.setDouble('stopLat', pos.latitude);
    await _p.setDouble('stopLng', pos.longitude);
    await _p.setString('stopSince', DateTime.now().toIso8601String());
    await _p.setBool('stopOn', false);
  }

  Future<void> _endStop(Position pos) async {
    if (_p.getBool('stopOn') ?? false) {
      final since = DateTime.parse(_p.getString('stopSince')!);
      final mins = DateTime.now().difference(since).inMinutes;
      await log('stop_end', pos: pos, extra: {
        'place_name': _p.getString('stopName'), 'place_type': _p.getString('stopType'),
        'emirate': _p.getString('stopEmirate'), 'stop_minutes': mins,
      });
    }
    await _anchor(pos);
  }

  /// Shop / mosque / area name for a stop: OpenStreetMap first, phone geocoder as fallback.
  Future<Map<String, String?>> _whatIsHere(double lat, double lng) async {
    String name = 'Unknown area', type = 'area';
    String? emirate;
    try {
      final q = '[out:json][timeout:10];('
          'nwr(around:60,$lat,$lng)[amenity=place_of_worship][religion=muslim];'
          'nwr(around:60,$lat,$lng)[shop~"hardware|doityourself|trade|building_materials|paint|tiles|bathroom_furnishing|electrical"];'
          ');out tags 5;';
      final r = await http.post(Uri.parse('https://overpass-api.de/api/interpreter'), body: {'data': q}).timeout(const Duration(seconds: 12));
      final els = (jsonDecode(r.body)['elements'] as List?) ?? [];
      for (final e in els) {
        final t = (e['tags'] ?? {}) as Map;
        if (t['amenity'] == 'place_of_worship') { type = 'mosque'; name = (t['name:en'] ?? t['name'] ?? 'Masjid').toString(); break; }
        type = 'building_materials'; name = (t['name:en'] ?? t['name'] ?? 'Shop').toString();
      }
    } catch (_) {}
    try {
      final pm = (await placemarkFromCoordinates(lat, lng)).first;
      emirate = _emirateName(pm.administrativeArea, pm.locality);
      if (type == 'area') {
        name = [pm.subLocality, pm.locality].where((x) => x != null && x.isNotEmpty).join(', ');
        if (name.isEmpty) name = pm.street ?? 'Unknown area';
      }
    } catch (_) {}
    return {'name': name, 'type': type, 'emirate': emirate};
  }

  static String? _emirateName(String? admin, String? locality) {
    final s = '${admin ?? ''} ${locality ?? ''}'.toLowerCase();
    if (s.contains('abu dhabi') || s.contains('al ain')) return 'Abu Dhabi';
    if (s.contains('dubai')) return 'Dubai';
    if (s.contains('sharjah')) return 'Sharjah';
    if (s.contains('ajman')) return 'Ajman';
    if (s.contains('umm al') || s.contains('quwain')) return 'Umm Al Quwain';
    if (s.contains('ras al') || s.contains('khaimah')) return 'Ras Al Khaimah';
    if (s.contains('fujairah')) return 'Fujairah';
    return null;
  }

  Future<void> _emirate(Position pos) async {
    try {
      final pm = (await placemarkFromCoordinates(pos.latitude, pos.longitude)).first;
      final now = _emirateName(pm.administrativeArea, pm.locality);
      final was = _p.getString('emirate');
      if (now == null || now == was) return;
      if (was != null) await log('exit_emirate', pos: pos, extra: {'emirate': was});
      await log('enter_emirate', pos: pos, extra: {'emirate': now});
      await _p.setString('emirate', now);
    } catch (_) {}
  }

  // ---------- reminders (every minute) ----------
  Future<void> _minuteCheck() async {
    if (me == null) return;
    _newDayCheck();
    if (isSunday) return;
    final now = DateTime.now();
    final p = me!.dutyStart.split(':');
    final duty = DateTime(now.year, now.month, now.day, int.parse(p[0]), int.parse(p[1]));
    final timeIn = _p.getBool('timeIn') ?? false;
    if (now.isAfter(duty) && (!started || !timeIn) && !(_p.getBool('remStart') ?? false)) {
      await _p.setBool('remStart', true);
      final what = me!.startMode == 'room_leave' ? 'room-il ninnu irangiyittilla' : 'warehouse-il ethiyittilla';
      await notify(1, 'Duty time kazhinju', timeIn ? 'Ningal $what.' : 'Time IN ittittilla. Udane time idu.');
    }
  }

  // ---------- manual buttons ----------
  Future<void> timeIn() async { await log('time_in', pos: _last); await _p.setBool('timeIn', true); }
  Future<void> timeOut() async { await log('time_out', pos: _last); await _p.setBool('timeOut', true); }
  bool get didTimeIn => _p.getBool('timeIn') ?? false;
  bool get didTimeOut => _p.getBool('timeOut') ?? false;

  Future<void> voiceNote(String storagePath) async {
    await log('note', pos: _last, extra: {'voice_path': storagePath});
  }
}

class Clock {
  static String now() {
    final n = DateTime.now();
    final h = n.hour % 12 == 0 ? 12 : n.hour % 12;
    return '$h:${n.minute.toString().padLeft(2, '0')} ${n.hour < 12 ? 'AM' : 'PM'}';
  }
}
