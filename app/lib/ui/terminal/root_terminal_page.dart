import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:xterm/xterm.dart';

import '../../l10n/l10n.dart';

/// A local OS terminal, separate from engine sessions and the iSH guest.
/// Disconnecting destroys its PTY; no reconnect silently reruns a command.
class RootTerminalPage extends StatefulWidget {
  const RootTerminalPage({super.key});

  @override
  State<RootTerminalPage> createState() => _RootTerminalPageState();
}

class _RootTerminalPageState extends State<RootTerminalPage> {
  static const _methods = MethodChannel('dsh/root-terminal');
  static const _events = EventChannel('dsh/root-terminal/events');
  final _terminal = Terminal(maxLines: 2000);
  StreamSubscription<dynamic>? _subscription;
  StreamController<List<int>>? _bytes;
  StreamSubscription<String>? _decoded;
  String? _session;
  String? _error;
  bool _busy = false;
  bool _live = false;
  int _cols = 80;
  int _rows = 24;
  Timer? _resize;
  Future<void> _writes = Future.value();

  @override
  void initState() {
    super.initState();
    _subscription = _events.receiveBroadcastStream().listen(_event, onError: (Object error) => _failed(error));
    _terminal.onOutput = _input;
    _terminal.onResize = (cols, rows, _, _) {
      _cols = cols.clamp(1, 1000);
      _rows = rows.clamp(1, 1000);
      _resize?.cancel();
      _resize = Timer(const Duration(milliseconds: 150), () async {
        final session = _session;
        if (session == null || !_live) return;
        try {
          await _methods.invokeMethod<void>('resize', {'session': session, 'cols': _cols, 'rows': _rows});
        } catch (error) { _failed(error); }
      });
    };
  }

  void _failed(Object error, {bool disconnect = true}) {
    if (!mounted) return;
    final code = error is PlatformException ? error.code : 'connection_lost';
    _session = null;
    _early.clear();
    _resize?.cancel();
    unawaited(_bytes?.close());
    _bytes = null;
    setState(() { _error = code; _live = false; _busy = false; });
    if (disconnect) {
      unawaited(_methods.invokeMethod<void>('disconnect').catchError((Object _) {}));
    }
  }

  Future<void> _open() async {
    if (_busy || _live) return;
    setState(() { _busy = true; _error = null; });
    // Start with no stale session id so early output from the new PTY is held.
    _session = null;
    try {
      final status = await _methods.invokeMapMethod<String, dynamic>('status');
      if (status?['authenticated'] != true || status?['euid'] != 0) {
        throw PlatformException(code: 'not_authorized');
      }
      // Output may precede the open response. Subscribe before requesting open,
      // and retain events until the returned session id is known.
      _early.clear();
      final reply = await _methods.invokeMapMethod<String, dynamic>('open', {'cols': _cols, 'rows': _rows});
      final session = reply?['session'];
      if (session is! String || session.isEmpty) throw PlatformException(code: 'invalid_response');
      if (!mounted) { await _methods.invokeMethod<void>('disconnect'); return; }
      _session = session;
      await _decoded?.cancel();
      await _bytes?.close();
      _bytes = StreamController<List<int>>();
      _decoded = _bytes!.stream.transform(const Utf8Decoder(allowMalformed: true)).listen(_terminal.write);
      setState(() { _live = true; _busy = false; });
      for (final event in _early) { _event(event); }
      _early.clear();
    } catch (error) { _early.clear(); _failed(error); }
  }

  final List<Map<dynamic, dynamic>> _early = [];

  void _event(dynamic raw) {
    if (!mounted || raw is! Map) return;
    if (raw['event'] == 'disconnected') {
      _failed(PlatformException(code: raw['error'] as String? ?? 'connection_lost'), disconnect: false);
      return;
    }
    if (_session == null && _busy) {
      _early.add(raw);
      return;
    }
    if (raw['session'] != _session) return;
    if (raw['event'] == 'output' && raw['data'] is String) {
      try { _bytes?.add(base64Decode(raw['data'] as String)); }
      catch (error) { _failed(error); }
    } else if (raw['event'] == 'exit') {
      unawaited(_bytes?.close());
      _bytes = null;
      _session = null;
      setState(() { _live = false; });
    }
  }

  void _input(String text) {
    final session = _session;
    if (!_live || session == null) return;
    final bytes = utf8.encode(text);
    // Serialize input and cap each protocol message. A failed write stops this
    // stream instead of dropping the middle of a pasted command.
    _writes = _writes.then((_) async {
      for (var at = 0; at < bytes.length; at += 32768) {
        if (!_live || _session != session) return;
        final end = (at + 32768).clamp(0, bytes.length);
        await _methods.invokeMethod<void>('input', {
          'session': session, 'data': base64Encode(bytes.sublist(at, end)),
        });
      }
    }).catchError((Object error) { _failed(error); });
  }

  Future<void> _close() async {
    final session = _session;
    if (session == null) return;
    try {
      await _methods.invokeMethod<void>('close', {'session': session});
      // Only the helper's exit event confirms process cleanup.
    } catch (error) { _failed(error); }
  }

  @override
  void dispose() {
    _resize?.cancel();
    unawaited(_subscription?.cancel());
    unawaited(_decoded?.cancel());
    unawaited(_bytes?.close());
    unawaited(_methods.invokeMethod<void>('disconnect').catchError((Object _) {}));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return Scaffold(
      appBar: AppBar(title: Text(l10n.rootTerminalTitle)),
      body: SafeArea(child: Column(children: [
        Padding(padding: const EdgeInsets.all(16), child: Text(l10n.rootTerminalHint)),
        if (_error != null)
          Padding(padding: const EdgeInsets.all(16), child: Text('${l10n.rootTerminalUnavailable} ($_error)')),
        Padding(padding: const EdgeInsets.symmetric(horizontal: 16), child: Row(children: [
          Expanded(child: Text(_live ? l10n.rootTerminalVerified : l10n.rootTerminalDisconnected)),
          TextButton(onPressed: _busy ? null : _live ? _close : _open,
            child: Text(_live ? l10n.rootTerminalClose : l10n.rootTerminalConnect)),
        ])),
        Expanded(child: TerminalView(_terminal, readOnly: !_live, autofocus: false)),
      ])),
    );
  }
}
