import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:collection/collection.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:nearby_connections/nearby_connections.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

const serviceId = 'com.example.bluechat';
const teal = Color(0xFF0B6E69);
final navKey = GlobalKey<NavigatorState>();
final store = ChatStore();

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await store.load();
  runApp(MaterialApp(
    navigatorKey: navKey,
    debugShowCheckedModeBanner: false,
    theme: ThemeData(
        colorSchemeSeed: teal,
        scaffoldBackgroundColor: const Color(0xFFF3F8F7)),
    darkTheme: ThemeData(colorSchemeSeed: teal, brightness: Brightness.dark),
    builder: (_, child) =>
        Directionality(textDirection: TextDirection.rtl, child: child!),
    home: const Home(),
  ));
}

/// الاتصال والإرسال وحفظ المحادثات
class ChatStore extends ChangeNotifier {
  late SharedPreferences prefs;
  final notes = FlutterLocalNotificationsPlugin();
  String me = '';
  String? openPeer;
  bool searching = false;

  Map<String, List<dynamic>> chats = {}; // اسم الجهاز -> الرسائل
  final found = <String, String>{}; // id -> name
  final names = <String, String>{}; // id -> name
  final online = <String, String>{}; // name -> id
  final progress = <int, double>{};
  final _files = <int, String>{}; // uri وارد
  final _fileNames = <int, String>{};
  final _done = <int>{};

  Future<void> load() async {
    prefs = await SharedPreferences.getInstance();
    me = prefs.getString('me') ?? 'مستخدم-${1000 + Random().nextInt(9000)}';
    await prefs.setString('me', me);
    chats = Map<String, List<dynamic>>.from(
        jsonDecode(prefs.getString('chats') ?? '{}'));
    await notes.initialize(const InitializationSettings(
        android: AndroidInitializationSettings('@mipmap/ic_launcher')));
  }

  Future<void> start() async {
    await [
      Permission.location,
      Permission.bluetoothScan,
      Permission.bluetoothAdvertise,
      Permission.bluetoothConnect,
      Permission.nearbyWifiDevices,
      Permission.notification,
    ].request();
    if (!await Permission.location.serviceStatus.isEnabled) {
      toast('شغّل خدمة الموقع (GPS) ثم أعد البحث');
      return;
    }
    try {
      await stop();
      await Nearby().startAdvertising(me, Strategy.P2P_CLUSTER,
          serviceId: serviceId,
          onConnectionInitiated: _confirm,
          onConnectionResult: _result,
          onDisconnected: _lost);
      await Nearby().startDiscovery(me, Strategy.P2P_CLUSTER,
          serviceId: serviceId, onEndpointFound: (id, name, _) {
        found[id] = name;
        notifyListeners();
      }, onEndpointLost: (id) {
        found.remove(id);
        notifyListeners();
      });
      searching = true;
    } catch (e) {
      toast('تعذر البحث. فعّل البلوتوث والموقع ووافق على الأذونات.\n$e');
    }
    notifyListeners();
  }

  Future<void> stop() async {
    await Nearby().stopAdvertising();
    await Nearby().stopDiscovery();
    searching = false;
  }

  void toast(String text) {
    final c = navKey.currentContext;
    if (c != null) {
      ScaffoldMessenger.of(c).showSnackBar(SnackBar(content: Text(text)));
    }
  }

  Future<void> connect(String id) async {
    try {
      await Nearby().requestConnection(me, id,
          onConnectionInitiated: _confirm,
          onConnectionResult: _result,
          onDisconnected: _lost);
    } catch (e) {
      toast('تعذر الاتصال، حاول مرة أخرى');
    }
  }

  // تأكيد الرمز على الجهازين يمنع الاتصال بالشخص الخطأ
  void _confirm(String id, ConnectionInfo info) {
    names[id] = info.endpointName;
    showDialog(
      context: navKey.currentContext!,
      barrierDismissible: false,
      builder: (c) => AlertDialog(
        title: Text('الاتصال مع ${info.endpointName}؟'),
        content: Text('تأكد أن الرمز نفسه يظهر عند الطرف الآخر:\n'
            '${info.authenticationToken}'),
        actions: [
          TextButton(
              onPressed: () {
                Navigator.pop(c);
                Nearby().rejectConnection(id);
              },
              child: const Text('رفض')),
          FilledButton(
              onPressed: () {
                Navigator.pop(c);
                Nearby().acceptConnection(id,
                    onPayLoadRecieved: _receive,
                    onPayloadTransferUpdate: _update);
              },
              child: const Text('قبول')),
        ],
      ),
    );
  }

  void _result(String id, Status status) {
    if (status == Status.CONNECTED) {
      final name = names[id]!;
      online[name] = id;
      found.remove(id);
      chats.putIfAbsent(name, () => []);
      _save();
    } else {
      toast('لم يكتمل الاتصال');
    }
  }

  void _lost(String id) {
    online.remove(names[id]);
    notifyListeners();
  }

  void _add(String peer, Map<String, dynamic> msg) {
    chats.putIfAbsent(peer, () => []).add(msg);
    _save();
    if (msg['mine'] != true && openPeer != peer) {
      notes.show(
          peer.hashCode,
          peer,
          msg['text'] ?? msg['name'],
          const NotificationDetails(
              android: AndroidNotificationDetails('msg', 'الرسائل',
                  importance: Importance.high, priority: Priority.high)));
    }
  }

  void _save() {
    prefs.setString('chats', jsonEncode(chats));
    notifyListeners();
  }

  Future<void> sendText(String peer, String text) async {
    final id = online[peer];
    if (id == null || text.trim().isEmpty) return;
    try {
      await Nearby().sendBytesPayload(
          id, Uint8List.fromList(utf8.encode(jsonEncode({'text': text}))));
      _add(peer, {'mine': true, 'text': text, 'at': _now()});
    } catch (_) {
      toast('لم تُرسل الرسالة، أعد الاتصال');
    }
  }

  int _now() => DateTime.now().millisecondsSinceEpoch;

  Future<void> rename(String name) async {
    if (name.trim().isEmpty) return;
    me = name.trim();
    await prefs.setString('me', me);
    if (searching) await start();
    notifyListeners();
  }

  Future<void> delete(String peer) async {
    for (final m in chats[peer] ?? []) {
      final path = m['path'];
      if (path != null && await File(path).exists()) await File(path).delete();
    }
    chats.remove(peer);
    _save();
  }

  Future<String> _newPath(String name) async {
    final dir = await getApplicationDocumentsDirectory();
    final safe = name.split(RegExp(r'[/\\]')).last;
    return '${dir.path}/${DateTime.now().microsecondsSinceEpoch}_$safe';
  }

  Future<void> sendFile(String peer) async {
    final pick = await FilePicker.platform.pickFiles();
    final id = online[peer];
    if (pick == null || id == null) return;
    try {
      final name = pick.files.single.name;
      final path = await _newPath(name);
      await File(pick.files.single.path!).copy(path);
      final pid = await Nearby().sendFilePayload(id, path);
      await Nearby().sendBytesPayload(
          id,
          Uint8List.fromList(
              utf8.encode(jsonEncode({'file': pid, 'name': name}))));
      _add(peer,
          {'mine': true, 'name': name, 'path': path, 'pid': pid, 'at': _now()});
    } catch (_) {
      toast('لم يُرسل الملف، حاول مرة أخرى');
    }
  }

  void _receive(String id, Payload p) {
    if (p.type == PayloadType.BYTES) {
      final data = jsonDecode(utf8.decode(p.bytes!));
      if (data['text'] != null) {
        _add(names[id]!, {'mine': false, 'text': data['text'], 'at': _now()});
      } else {
        _fileNames[data['file']] = data['name'];
        _finish(id, data['file']);
      }
    } else if (p.type == PayloadType.FILE) {
      _files[p.id] = p.uri!;
      _finish(id, p.id);
    }
  }

  void _update(String id, PayloadTransferUpdate u) {
    if (u.status == PayloadStatus.IN_PROGRESS && u.totalBytes > 0) {
      progress[u.id] = u.bytesTransferred / u.totalBytes;
    } else {
      progress.remove(u.id);
      if (u.status == PayloadStatus.SUCCESS) {
        _done.add(u.id);
        _finish(id, u.id);
      } else {
        toast('فشل النقل، أعد الإرسال');
      }
    }
    notifyListeners();
  }

  // يُحفظ الملف بعد وصول محتواه واسمه معاً
  Future<void> _finish(String id, int pid) async {
    if (!_done.contains(pid) ||
        !_files.containsKey(pid) ||
        !_fileNames.containsKey(pid)) return;
    final uri = _files.remove(pid)!;
    final name = _fileNames.remove(pid)!;
    final path = await _newPath(name);
    if (await Nearby().copyFileAndDeleteOriginal(uri, path)) {
      _add(names[id]!,
          {'mine': false, 'name': name, 'path': path, 'at': _now()});
    }
  }
}

String clock(int? ms) {
  if (ms == null) return '';
  final t = DateTime.fromMillisecondsSinceEpoch(ms);
  return '${t.hour}:${t.minute.toString().padLeft(2, '0')}';
}

Future<bool> ask(BuildContext c, String title, {Widget? body}) async =>
    await showDialog<bool>(
        context: c,
        builder: (d) => AlertDialog(title: Text(title), content: body, actions: [
              TextButton(
                  onPressed: () => Navigator.pop(d, false),
                  child: const Text('إلغاء')),
              FilledButton(
                  onPressed: () => Navigator.pop(d, true),
                  child: const Text('تأكيد')),
            ])) ??
    false;

class Home extends StatelessWidget {
  const Home({super.key});

  Future<void> editName(BuildContext c) async {
    var name = store.me;
    if (await ask(c, 'اسمك الظاهر للآخرين',
        body: TextFormField(
            initialValue: name, maxLength: 24, onChanged: (v) => name = v))) {
      await store.rename(name);
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: store,
        builder: (context, _) => Scaffold(
          appBar: AppBar(
            backgroundColor: teal,
            foregroundColor: Colors.white,
            title: const Text('BlueChat'),
            actions: [
              IconButton(
                  tooltip: 'تغيير الاسم',
                  onPressed: () => editName(context),
                  icon: const Icon(Icons.edit))
            ],
          ),
          body: ListView(children: [
            // لوحة الرادار
            Container(
              color: teal,
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
              child: Column(children: [
                Stack(alignment: Alignment.center, children: [
                  SizedBox.square(
                      dimension: 96,
                      child: CircularProgressIndicator(
                          value: store.searching ? null : 1,
                          strokeWidth: 2,
                          color: Colors.white54)),
                  IconButton.filled(
                      iconSize: 36,
                      style: IconButton.styleFrom(
                          backgroundColor: Colors.white,
                          foregroundColor: teal),
                      tooltip: 'ابحث عن قريبين',
                      onPressed: store.start,
                      icon: const Icon(Icons.bluetooth_searching)),
                ]),
                const SizedBox(height: 12),
                Text(
                    store.searching
                        ? 'أبحث الآن، تظهر باسم ${store.me}'
                        : 'اضغط للبحث عن قريبين',
                    style: const TextStyle(color: Colors.white)),
              ]),
            ),
            for (final e in store.found.entries)
              Card(
                margin: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                child: ListTile(
                  leading: const Icon(Icons.smartphone),
                  title: Text(e.value),
                  trailing: FilledButton(
                      onPressed: () => store.connect(e.key),
                      child: const Text('اتصال')),
                ),
              ),
            if (store.chats.isEmpty && store.found.isEmpty)
              const Padding(
                  padding: EdgeInsets.all(32),
                  child: Text('افتح التطبيق على هاتفين متقاربين ثم ابحث.',
                      textAlign: TextAlign.center)),
            for (final peer in store.chats.keys)
              ListTile(
                leading: Badge(
                    isLabelVisible: store.online.containsKey(peer),
                    backgroundColor: Colors.green,
                    child: CircleAvatar(child: Text(peer.characters.first))),
                title: Text(peer),
                subtitle: Text(
                    store.chats[peer]!.isEmpty
                        ? 'لا توجد رسائل بعد'
                        : store.chats[peer]!.last['text'] ??
                            store.chats[peer]!.last['name'],
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis),
                onTap: () => Navigator.push(context,
                    MaterialPageRoute(builder: (_) => Chat(peer))),
                onLongPress: () async {
                  if (await ask(context, 'حذف المحادثة وملفاتها؟')) {
                    await store.delete(peer);
                  }
                },
              ),
          ]),
        ),
      );
}

class Chat extends StatefulWidget {
  const Chat(this.peer, {super.key});
  final String peer;
  @override
  State<Chat> createState() => _ChatState();
}

class _ChatState extends State<Chat> {
  final input = TextEditingController();

  @override
  void initState() {
    super.initState();
    store.openPeer = widget.peer;
  }

  @override
  void dispose() {
    store.openPeer = null;
    input.dispose();
    super.dispose();
  }

  void send() {
    store.sendText(widget.peer, input.text);
    input.clear();
  }

  Widget bubble(Map m) {
    final colors = Theme.of(context).colorScheme;
    final mine = m['mine'] == true;
    final path = m['path'] as String?;
    final isImage = path != null &&
        RegExp(r'\.(jpe?g|png|gif|webp)$', caseSensitive: false).hasMatch(path);
    return Align(
      alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
      child: GestureDetector(
        onTap: path == null ? null : () => OpenFilex.open(path),
        child: Container(
          constraints: const BoxConstraints(maxWidth: 280),
          margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 3),
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
              color: mine
                  ? colors.primaryContainer
                  : colors.surfaceContainerHighest,
              borderRadius: BorderRadiusDirectional.only(
                  topStart: const Radius.circular(18),
                  topEnd: const Radius.circular(18),
                  bottomStart: Radius.circular(mine ? 4 : 18),
                  bottomEnd: Radius.circular(mine ? 18 : 4))),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            if (isImage)
              ClipRRect(
                  borderRadius: BorderRadius.circular(12),
                  child: Image.file(File(path),
                      cacheWidth: 600,
                      errorBuilder: (_, __, ___) =>
                          const Icon(Icons.broken_image))),
            if (path != null && !isImage) const Icon(Icons.insert_drive_file),
            Text(m['text'] ?? m['name']),
            Text(clock(m['at']),
                style: Theme.of(context).textTheme.labelSmall),
            if (store.progress[m['pid']] != null)
              LinearProgressIndicator(value: store.progress[m['pid']]),
          ]),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: store,
        builder: (context, _) {
          final list = store.chats[widget.peer] ?? [];
          final on = store.online.containsKey(widget.peer);
          final near = store.found.entries
              .where((e) => e.value == widget.peer)
              .firstOrNull;
          return Scaffold(
            appBar: AppBar(title: Text(widget.peer)),
            body: SafeArea(
              child: Column(children: [
                if (!on)
                  ListTile(
                    tileColor: Theme.of(context).colorScheme.errorContainer,
                    title: const Text('غير متصل'),
                    trailing: TextButton(
                        onPressed: near == null
                            ? store.start
                            : () => store.connect(near.key),
                        child: Text(near == null ? 'ابحث' : 'أعد الاتصال')),
                  ),
                Expanded(
                    child: ListView.builder(
                        reverse: true,
                        itemCount: list.length,
                        itemBuilder: (_, i) =>
                            bubble(list[list.length - 1 - i]))),
                Padding(
                  padding: const EdgeInsets.all(8),
                  child: Row(children: [
                    IconButton(
                        tooltip: 'إرفاق ملف أو صورة',
                        onPressed:
                            on ? () => store.sendFile(widget.peer) : null,
                        icon: const Icon(Icons.attach_file)),
                    Expanded(
                        child: TextField(
                            controller: input,
                            enabled: on,
                            minLines: 1,
                            maxLines: 4,
                            maxLength: 4000,
                            decoration: const InputDecoration(
                                hintText: 'اكتب رسالة',
                                counterText: '',
                                filled: true,
                                border: OutlineInputBorder(
                                    borderSide: BorderSide.none,
                                    borderRadius: BorderRadius.all(
                                        Radius.circular(24)))))),
                    IconButton.filled(
                        tooltip: 'إرسال',
                        onPressed: on ? send : null,
                        icon: const Icon(Icons.send)),
                  ]),
                ),
              ]),
            ),
          );
        },
      );
}