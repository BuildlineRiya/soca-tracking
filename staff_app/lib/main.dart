import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:record/record.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'tracker.dart';

const supabaseUrl = 'https://aqeczuajualxripxzwcd.supabase.co';
const supabaseKey = 'sb_publishable_YyEmFYaNcjj-ZyQJwORrPg_o2km6_jg';
const brand = Color(0xFF00463C);

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Supabase.initialize(url: supabaseUrl, anonKey: supabaseKey);
  runApp(const SocaApp());
}

class SocaApp extends StatelessWidget {
  const SocaApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'Soca Tracking',
        debugShowCheckedModeBanner: false,
        theme: ThemeData(colorSchemeSeed: brand, useMaterial3: true),
        home: const Gate(),
      );
}

/// Decides: register phone → wait for approval → permissions → home.
class Gate extends StatefulWidget {
  const Gate({super.key});
  @override
  State<Gate> createState() => _GateState();
}

class _GateState extends State<Gate> {
  String stage = 'loading'; // loading | register | waiting | perms | home
  Profile? profile;
  Timer? poll;

  @override
  void initState() { super.initState(); _check(); }
  @override
  void dispose() { poll?.cancel(); super.dispose(); }

  Future<void> _check() async {
    if (sb.auth.currentSession == null) { setState(() => stage = 'register'); return; }
    final rows = await sb.rpc('my_profile') as List;
    if (rows.isEmpty) {
      setState(() => stage = 'waiting');
      poll ??= Timer.periodic(const Duration(seconds: 10), (_) => _check());
      return;
    }
    poll?.cancel(); poll = null;
    final r = rows.first;
    profile = Profile(r['staff_id'], r['name'], r['role'], r['start_mode'], r['duty_start'],
        List<String>.from(r['territories'] ?? []), r['room_location_id']);
    final ok = await _hasPerms();
    setState(() => stage = ok ? 'home' : 'perms');
    if (ok) await Tracker.I.start(profile!);
  }

  Future<bool> _hasPerms() async {
    final p = await Geolocator.checkPermission();
    return p == LocationPermission.always;
  }

  @override
  Widget build(BuildContext context) {
    switch (stage) {
      case 'register': return RegisterPage(onDone: _check);
      case 'waiting': return const Info(title: 'Waiting for approval',
          text: 'Ningalude phone register aayi. Manager approve cheythaal app thaniye thurakkum.\n\nYour phone is registered. It opens automatically once the manager approves it.');
      case 'perms': return PermsPage(onDone: _check);
      case 'home': return HomePage(profile: profile!);
      default: return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
  }
}

class Info extends StatelessWidget {
  final String title, text;
  const Info({super.key, required this.title, required this.text});
  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: Text(title), backgroundColor: brand, foregroundColor: Colors.white),
        body: Padding(padding: const EdgeInsets.all(24), child: Text(text, style: const TextStyle(fontSize: 17))),
      );
}

class RegisterPage extends StatefulWidget {
  final VoidCallback onDone;
  const RegisterPage({super.key, required this.onDone});
  @override
  State<RegisterPage> createState() => _RegisterPageState();
}

class _RegisterPageState extends State<RegisterPage> {
  final name = TextEditingController(), phone = TextEditingController();
  bool busy = false; String? err;

  Future<void> _go() async {
    if (name.text.trim().isEmpty || phone.text.trim().length < 9) { setState(() => err = 'Name and phone number please'); return; }
    setState(() { busy = true; err = null; });
    try {
      final res = await sb.auth.signInAnonymously();
      await sb.from('devices').insert({
        'auth_user_id': res.user!.id,
        'phone_entered': phone.text.trim(),
        'name_entered': name.text.trim(),
        'device_info': Platform.operatingSystemVersion,
      });
      widget.onDone();
    } catch (e) { setState(() { err = 'Error: $e'; busy = false; }); }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Soca Tracking'), backgroundColor: brand, foregroundColor: Colors.white),
        body: ListView(padding: const EdgeInsets.all(24), children: [
          const Text('Register this phone', style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold)),
          const SizedBox(height: 8),
          const Text('Ningalude peru, phone number idu. Manager approve cheyyum.'),
          const SizedBox(height: 20),
          TextField(controller: name, decoration: const InputDecoration(labelText: 'Name', border: OutlineInputBorder())),
          const SizedBox(height: 12),
          TextField(controller: phone, keyboardType: TextInputType.phone, decoration: const InputDecoration(labelText: 'Phone (05x xxx xxxx)', border: OutlineInputBorder())),
          const SizedBox(height: 20),
          FilledButton(onPressed: busy ? null : _go, child: Padding(padding: const EdgeInsets.all(12), child: Text(busy ? 'Please wait…' : 'Register'))),
          if (err != null) Padding(padding: const EdgeInsets.only(top: 12), child: Text(err!, style: const TextStyle(color: Colors.red))),
        ]),
      );
}

class PermsPage extends StatelessWidget {
  final VoidCallback onDone;
  const PermsPage({super.key, required this.onDone});

  Future<void> _ask() async {
    await Permission.notification.request();
    await Permission.microphone.request();
    var p = await Geolocator.requestPermission();
    if (p == LocationPermission.whileInUse) p = await Geolocator.requestPermission();
    if (p != LocationPermission.always) await Geolocator.openAppSettings();
    await Permission.ignoreBatteryOptimizations.request();
    onDone();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Permissions'), backgroundColor: brand, foregroundColor: Colors.white),
        body: ListView(padding: const EdgeInsets.all(24), children: [
          const Text('Location: "Allow all the time"', style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold)),
          const SizedBox(height: 10),
          const Text('Duty track cheyyaan location "Allow all the time" venam. Settings thurakkumbol Location → "Allow all the time" select cheyyuka. Battery saver-ilninnum ee app ozhivaakkuka.'),
          const SizedBox(height: 24),
          FilledButton(onPressed: _ask, child: const Padding(padding: EdgeInsets.all(12), child: Text('Give permission'))),
          const SizedBox(height: 12),
          OutlinedButton(onPressed: onDone, child: const Text('I have allowed it — continue')),
        ]),
      );
}

class HomePage extends StatefulWidget {
  final Profile profile;
  const HomePage({super.key, required this.profile});
  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final rec = AudioRecorder();
  bool recording = false;
  String status = Tracker.I.lastStatus;
  StreamSubscription<String>? sub;

  @override
  void initState() { super.initState(); sub = Tracker.I.status.stream.listen((s) => setState(() => status = s)); }
  @override
  void dispose() { sub?.cancel(); rec.dispose(); super.dispose(); }

  void _snack(String s) => ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(s)));

  Future<void> _voice() async {
    if (!recording) {
      if (!await rec.hasPermission()) { _snack('Microphone permission venam'); return; }
      final dir = await getTemporaryDirectory();
      await rec.start(const RecordConfig(encoder: AudioEncoder.aacLc), path: '${dir.path}/note.m4a');
      setState(() => recording = true);
      return;
    }
    final path = await rec.stop();
    setState(() => recording = false);
    if (path == null) return;
    final key = '${widget.profile.staffId}/${DateTime.now().millisecondsSinceEpoch}.m4a';
    try {
      await sb.storage.from('voice-notes').upload(key, File(path));
      await Tracker.I.voiceNote(key);
      _snack('Voice note ayachu ✓');
    } catch (e) { _snack('Error: $e'); }
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.profile;
    return Scaffold(
      appBar: AppBar(title: Text('Hi ${p.name}'), backgroundColor: brand, foregroundColor: Colors.white),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        Card(child: ListTile(leading: const Icon(Icons.gps_fixed, color: brand), title: const Text('Tracking'), subtitle: Text(status))),
        const SizedBox(height: 8),
        Row(children: [
          Expanded(child: FilledButton.icon(
            onPressed: Tracker.I.didTimeIn ? null : () async { await Tracker.I.timeIn(); setState(() {}); _snack('Time IN ✓'); },
            icon: const Icon(Icons.login), label: Padding(padding: const EdgeInsets.all(14), child: Text(Tracker.I.didTimeIn ? 'Time IN done' : 'Time IN')))),
          const SizedBox(width: 12),
          Expanded(child: FilledButton.icon(
            style: FilledButton.styleFrom(backgroundColor: Colors.deepOrange),
            onPressed: Tracker.I.didTimeOut ? null : () async { await Tracker.I.timeOut(); setState(() {}); _snack('Time OUT ✓'); },
            icon: const Icon(Icons.logout), label: Padding(padding: const EdgeInsets.all(14), child: Text(Tracker.I.didTimeOut ? 'Time OUT done' : 'Time OUT')))),
        ]),
        const SizedBox(height: 12),
        OutlinedButton.icon(
          onPressed: _voice,
          icon: Icon(recording ? Icons.stop_circle : Icons.mic, color: recording ? Colors.red : brand),
          label: Padding(padding: const EdgeInsets.all(14), child: Text(recording ? 'Stop & send voice note' : 'Voice note (optional)')),
        ),
        const SizedBox(height: 20),
        if (p.role == 'salesman') MyDay(staffName: p.name),
      ]),
    );
  }
}

/// Today's personal scorecard (salesmen).
class MyDay extends StatefulWidget {
  final String staffName;
  const MyDay({super.key, required this.staffName});
  @override
  State<MyDay> createState() => _MyDayState();
}

class _MyDayState extends State<MyDay> {
  Map<String, dynamic>? r;
  String? err;
  @override
  void initState() { super.initState(); _load(); }

  Future<void> _load() async {
    try {
      final today = DateTime.now().toIso8601String().substring(0, 10);
      final rows = await sb.rpc('staff_daily_scorecard', params: {'p_day': today}) as List;
      setState(() => r = rows.cast<Map<String, dynamic>>().where((x) => x['name'] == widget.staffName).firstOrNull);
    } catch (e) { setState(() => err = '$e'); }
  }

  Color _c(String? c) => c == 'GREEN' ? Colors.green : c == 'BLUE' ? Colors.blue : Colors.red;
  String _hm(dynamic m) => m == null ? '—' : '${(m as num) ~/ 60}h ${(m % 60).toInt()}m';

  @override
  Widget build(BuildContext context) {
    if (err != null) return Text('Could not load: $err');
    if (r == null) return Card(child: ListTile(title: const Text('Innathe report'), subtitle: const Text('Data illa ithuvare'), trailing: IconButton(icon: const Icon(Icons.refresh), onPressed: _load)));
    final x = r!;
    Widget row(String a, String b) => Padding(padding: const EdgeInsets.symmetric(vertical: 4), child: Row(children: [Expanded(child: Text(a)), Text(b, style: const TextStyle(fontWeight: FontWeight.w600))]));
    return Card(child: Padding(padding: const EdgeInsets.all(16), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [
        const Expanded(child: Text('Innathe report', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold))),
        Container(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6), decoration: BoxDecoration(color: _c(x['colour']), borderRadius: BorderRadius.circular(20)),
          child: Text('${x['score']} ${x['colour']}', style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold))),
        IconButton(icon: const Icon(Icons.refresh), onPressed: _load),
      ]),
      const Divider(),
      row('Room-il ninnu irangiyath', '${x['left_room'] ?? '—'}${(x['late_minutes'] ?? 0) > 0 ? '  (${x['late_minutes']} min late)' : ''}'),
      row('Shops', '${x['shops_visited']} (${x['shop_minutes']} min)'),
      row('Veruthe ninnath', '${x['idle_minutes']} min'),
      row('Vandi odichath', _hm(x['driving_minutes'])),
      row('Time ittu', x['time_entry_done'] == true ? '✓' : '✗'),
      if (x['commute_aed'] != null) row('Company-kku yaathra chelavu', '${x['commute_km']} km = AED ${x['commute_aed']}'),
    ])));
  }
}
