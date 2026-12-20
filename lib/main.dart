import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

const defaultBase = 'https://api.openai.com/v1';
const defaultModel = 'gpt-6-astra';
const maxHistory = 20;
const instructions = '''
Kamu asisten AI untuk coding dan tanya jawab. Jawab langsung ke inti, dalam bahasa yang dipakai pengguna.
Jangan berasumsi. Jika permintaan ambigu atau informasi kurang, berhenti dan ajukan pertanyaan singkat sebelum mengerjakan.
Jika ada beberapa tafsiran, sebutkan semuanya, jangan pilih diam-diam. Jika ada cara yang lebih sederhana, katakan.
Tulis kode seminimal mungkin dan tanpa fitur yang tidak diminta.
Jika pengguna meminta file, tulis isinya dalam blok kode dengan format: ```bahasa title=nama_file.ext
''';

// ---------- Data ----------

class Msg {
  Msg(this.user, this.text, [this.image]);
  final bool user;
  final String text;
  final String? image;

  Map<String, dynamic> toJson() => {'user': user, 'text': text, 'image': image};
  factory Msg.fromJson(Map<String, dynamic> j) =>
      Msg(j['user'], j['text'], j['image']);
}

class Part {
  Part(this.text, this.code, [this.lang = '', this.name]);
  final String text;
  final bool code;
  final String lang;
  final String? name;
}

List<Part> parse(String s) {
  final parts = <Part>[];
  final re = RegExp(r'```([^\n]*)\n(.*?)```', dotAll: true);
  var last = 0;
  for (final m in re.allMatches(s)) {
    if (m.start > last) parts.add(Part(s.substring(last, m.start), false));
    final info = m.group(1)!.trim();
    final name = RegExp(r'title=(\S+)').firstMatch(info)?.group(1);
    parts.add(Part(m.group(2)!.trimRight(), true, info.split(' ').first, name));
    last = m.end;
  }
  if (last < s.length) parts.add(Part(s.substring(last), false));
  return parts;
}

// ---------- API ----------

Future<String> ask(
    String key, String base, String model, List<Msg> history) async {
  final recent = history.length > maxHistory
      ? history.sublist(history.length - maxHistory)
      : history;
  final messages = <Map<String, dynamic>>[
    {'role': 'system', 'content': instructions},
  ];
  for (final m in recent) {
    if (!m.user) {
      messages.add({'role': 'assistant', 'content': m.text});
    } else if (m.image == null) {
      messages.add({'role': 'user', 'content': m.text});
    } else {
      final b64 = base64Encode(await File(m.image!).readAsBytes());
      final mime = m.image!.endsWith('.png') ? 'png' : 'jpeg';
      messages.add({
        'role': 'user',
        'content': <Map<String, dynamic>>[
          if (m.text.isNotEmpty) {'type': 'text', 'text': m.text},
          {
            'type': 'image_url',
            'image_url': {'url': 'data:image/$mime;base64,$b64'},
          },
        ],
      });
    }
  }

  final url = '${base.replaceAll(RegExp(r'/+$'), '')}/chat/completions';
  final res = await http
      .post(
        Uri.parse(url),
        headers: {
          'Authorization': 'Bearer $key',
          'Content-Type': 'application/json',
        },
        body: jsonEncode({'model': model, 'messages': messages}),
      )
      .timeout(const Duration(minutes: 5));
  final body = utf8.decode(res.bodyBytes);
  if (res.statusCode != 200) throw 'Error ${res.statusCode}: $body';

  final content = jsonDecode(body)['choices'][0]['message']['content'];
  return content is String ? content : '';
}

// ---------- File ----------

Future<void> shareFile(String name, List<int> bytes) async {
  final dir = await getTemporaryDirectory();
  final f = File('${dir.path}/${name.replaceAll(RegExp(r'[\\/]'), '_')}');
  await f.writeAsBytes(bytes);
  await Share.shareXFiles([XFile(f.path)]);
}

Future<void> shareZip(List<Part> files) async {
  final a = Archive();
  for (final f in files) {
    final b = utf8.encode(f.text);
    a.addFile(ArchiveFile(f.name!, b.length, b));
  }
  await shareFile('proyek.zip', ZipEncoder().encode(a)!);
}

Future<void> sharePdf(String text) async {
  final doc = pw.Document();
  doc.addPage(pw.MultiPage(
    build: (_) => [for (final line in text.split('\n')) pw.Text(line)],
  ));
  await shareFile('jawaban.pdf', await doc.save());
}

void toast(BuildContext c, String s) =>
    ScaffoldMessenger.of(c).showSnackBar(SnackBar(content: Text(s)));

// ---------- UI ----------

void main() => runApp(const App());

class App extends StatelessWidget {
  const App({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'Astra Chat',
        theme: ThemeData(colorSchemeSeed: Colors.deepPurple, useMaterial3: true),
        home: const ChatPage(),
      );
}

class ChatPage extends StatefulWidget {
  const ChatPage({super.key});

  @override
  State<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends State<ChatPage> {
  final ctl = TextEditingController();
  late SharedPreferences prefs;
  List<Msg> msgs = [];
  String key = '';
  String base = defaultBase;
  String modelName = defaultModel;
  String? pending;
  bool loading = false;

  @override
  void initState() {
    super.initState();
    SharedPreferences.getInstance().then((p) {
      prefs = p;
      setState(() {
        key = p.getString('key') ?? '';
        base = p.getString('base') ?? defaultBase;
        modelName = p.getString('model') ?? defaultModel;
        final raw = p.getString('chat');
        if (raw != null) {
          msgs = (jsonDecode(raw) as List)
              .map((e) => Msg.fromJson(e as Map<String, dynamic>))
              .toList();
        }
      });
    });
  }

  Future<void> save() =>
      prefs.setString('chat', jsonEncode(msgs.map((m) => m.toJson()).toList()));

  Future<void> pick() async {
    final x = await ImagePicker()
        .pickImage(source: ImageSource.gallery, maxWidth: 1280, imageQuality: 80);
    if (x == null) return;
    final dir = await getApplicationDocumentsDirectory();
    final ext = x.path.toLowerCase().endsWith('.png') ? 'png' : 'jpg';
    final path = '${dir.path}/${DateTime.now().millisecondsSinceEpoch}.$ext';
    await File(x.path).copy(path);
    setState(() => pending = path);
  }

  Future<void> settings() async {
    final k = TextEditingController(text: key);
    final u = TextEditingController(text: base);
    final m = TextEditingController(text: modelName);
    await showDialog<void>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('Pengaturan API'),
        content: SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            TextField(
              controller: u,
              decoration: const InputDecoration(labelText: 'Base URL'),
            ),
            TextField(
              controller: m,
              decoration: const InputDecoration(labelText: 'Nama model'),
            ),
            TextField(
              controller: k,
              obscureText: true,
              decoration: const InputDecoration(labelText: 'API key'),
            ),
          ]),
        ),
        actions: [
          TextButton(
            onPressed: () async {
              key = k.text.trim();
              base = u.text.trim().isEmpty ? defaultBase : u.text.trim();
              modelName = m.text.trim().isEmpty ? defaultModel : m.text.trim();
              await prefs.setString('key', key);
              await prefs.setString('base', base);
              await prefs.setString('model', modelName);
              if (mounted) Navigator.pop(context);
            },
            child: const Text('Simpan'),
          ),
        ],
      ),
    );
  }

  Future<void> newChat() async {
    for (final m in msgs) {
      if (m.image != null) File(m.image!).delete().ignore();
    }
    setState(() => msgs = []);
    await save();
  }

  Future<void> send() async {
    final text = ctl.text.trim();
    if ((text.isEmpty && pending == null) || loading) return;
    if (key.isEmpty) {
      await settings();
      if (key.isEmpty) return;
    }
    final image = pending;
    setState(() {
      msgs.add(Msg(true, text, image));
      pending = null;
      ctl.clear();
      loading = true;
    });
    try {
      final reply = await ask(key, base, modelName, msgs);
      msgs.add(Msg(false, reply));
      await save();
    } catch (e) {
      msgs.removeLast();
      ctl.text = text;
      pending = image;
      if (mounted) toast(context, '$e');
    }
    if (mounted) setState(() => loading = false);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Astra Chat'),
        actions: [
          IconButton(icon: const Icon(Icons.add_comment_outlined), onPressed: newChat),
          IconButton(icon: const Icon(Icons.key), onPressed: settings),
        ],
      ),
      body: SafeArea(
        child: Column(children: [
          Expanded(
            child: ListView.builder(
              reverse: true,
              itemCount: msgs.length,
              itemBuilder: (_, i) => Bubble(msgs[msgs.length - 1 - i]),
            ),
          ),
          if (loading) const LinearProgressIndicator(),
          if (pending != null)
            Padding(
              padding: const EdgeInsets.all(8),
              child: Row(children: [
                Image.file(File(pending!), height: 60),
                IconButton(
                  icon: const Icon(Icons.close),
                  onPressed: () => setState(() => pending = null),
                ),
              ]),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
            child: Row(children: [
              IconButton(icon: const Icon(Icons.image_outlined), onPressed: pick),
              Expanded(
                child: TextField(
                  controller: ctl,
                  minLines: 1,
                  maxLines: 5,
                  decoration: const InputDecoration(
                    hintText: 'Tulis pesan...',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
              ),
              IconButton(icon: const Icon(Icons.send), onPressed: send),
            ]),
          ),
        ]),
      ),
    );
  }
}

class Bubble extends StatelessWidget {
  const Bubble(this.m, {super.key});
  final Msg m;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final parts = m.user ? [Part(m.text, false)] : parse(m.text);
    final files = parts.where((p) => p.code && p.name != null).toList();
    return Align(
      alignment: m.user ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        constraints:
            BoxConstraints(maxWidth: MediaQuery.of(context).size.width * 0.9),
        margin: const EdgeInsets.symmetric(vertical: 4, horizontal: 8),
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: m.user ? cs.primaryContainer : cs.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (m.image != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: Image.file(File(m.image!), height: 160),
              ),
            ),
          for (final p in parts)
            if (p.code)
              CodeBlock(p)
            else if (p.text.trim().isNotEmpty)
              SelectableText(p.text.trim()),
          if (!m.user && m.text.isNotEmpty)
            Row(children: [
              if (files.isNotEmpty)
                TextButton(
                    onPressed: () => shareZip(files), child: const Text('ZIP')),
              TextButton(
                  onPressed: () => sharePdf(m.text), child: const Text('PDF')),
            ]),
        ]),
      ),
    );
  }
}

class CodeBlock extends StatelessWidget {
  const CodeBlock(this.p, {super.key});
  final Part p;

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 6),
      decoration: BoxDecoration(
        color: const Color(0xFF1E1E1E),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Padding(
          padding: const EdgeInsets.only(left: 10),
          child: Row(children: [
            Expanded(
              child: Text(p.name ?? p.lang,
                  style: const TextStyle(color: Colors.white70, fontSize: 12)),
            ),
            IconButton(
              icon: const Icon(Icons.copy, size: 18, color: Colors.white70),
              onPressed: () {
                Clipboard.setData(ClipboardData(text: p.text));
                toast(context, 'Disalin');
              },
            ),
            IconButton(
              icon: const Icon(Icons.save_alt, size: 18, color: Colors.white70),
              onPressed: () => shareFile(p.name ?? 'kode.txt', utf8.encode(p.text)),
            ),
          ]),
        ),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.fromLTRB(10, 0, 10, 10),
          child: SelectableText(
            p.text,
            style: const TextStyle(
                fontFamily: 'monospace', fontSize: 13, color: Colors.white),
          ),
        ),
      ]),
    );
  }
}
