/// 全局语音播放管理器（聊天页语音消息互斥播放 + 时长探测）。
///
/// · **先下载后播放（定版修法）**：iepose 中转线对原生播放器的 Range 流式
///   请求处理异常（PlayerException (0) Source error），直连正常。故不再让
///   just_audio 直接 setUrl 拉远程流——改用 Dio（CookieJar 自动带登录态）把
///   /media/{mid}?preview=true 下载到本地缓存文件，再用 setFilePath 播本地
///   文件，时长也从本地文件读。与账号/登录态/播放逻辑无关，仅换取流方式。
/// · 全局唯一播放实例：同一时刻最多一条语音在播；点 B 打断 A（A 立即
///   stop+seek(0)+状态复位），B 从头播；点正在播的 → 停止复位；
///   playerStateStream 的 completed → 自动复位到未播放态。
///   复位定义：playingMid 置 null（消费端图标回未播放、波形回静态）。
/// · 专用探测器（第二个播放器实例，串行队列）：prefetchDuration 用
///   setFilePath 读本地文件时长后缓存（秒），**绝不 play、绝不打断当前播放**；
///   结果供 chip 显示 `<60s → N″ / ≥60s → M:SS`。
/// · 下载的语音按 mid 缓存留存（文件很小），命中缓存不重复下载；
///   缓存目录为文档目录 voice_cache/，LRU 上限裁剪（与现有媒体缓存同语义）。
/// · 消费端只从 voicePlaybackProvider 的状态流读（不自持播放器）；
///   离开聊天页 / 开始录音由调用方触发 stop()。
/// · 可注入点（playerFactory/proberFactory/urlResolver/voiceDownloader）
///   供互斥状态机单测换 fake。
library;

import 'dart:async';
import 'dart:io';

import '../../core/audio/tagged_sources.dart' show taggedFileSource, voiceMediaItem;

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:just_audio/just_audio.dart';
import 'package:path_provider/path_provider.dart';

import '../../core/api/api_client.dart';
import '../../core/chat/chat_media.dart';
import 'chat_toast.dart' show ChatToastTone, chatToastProvider;
import 'voice_diag.dart';
import 'voice_recorder.dart' show voiceDbg;

/// 2.4.12 条目五：播语音前的跨家族互斥钩子（停歌曲引擎）。
/// 用顶层可注入函数避免 voice_playback ↔ song_playback 的 import 循环；
/// 由 App 启动时 wiring（main.dart）：`voiceInterruptHook = () => ref.read(songPlaybackProvider.notifier).stop()`。
Future<void> Function()? voiceInterruptHook;

/// 网络步（resolve/下载/setFilePath/stop/seek）统一超时：
/// 任一步挂起都会让 toggle 的 await 卡住 → finally 永不执行 →
/// _busy 永久为 true，之后所有点击被静默挡掉（真机现象「点击没有反应」）。
const Duration _netTimeout = Duration(seconds: 10);

/// 语音缓存上限（文件很小，保留最近 100 条，超出按 mtime 淘汰最旧）
const int _voiceCacheCap = 100;

/// 下载失败异常：携带 HTTP 状态码，供诊断页原样显示
class VoiceDownloadError implements Exception {
  const VoiceDownloadError(this.statusCode, [this.detail = '']);
  final int statusCode;
  final String detail;

  @override
  String toString() =>
      'VoiceDownloadError(HTTP $statusCode)${detail.isEmpty ? '' : ' $detail'}';
}

/// 统一播放状态（抽象层，屏蔽 just_audio 类型；单测可直接构造）
class VoiceAudioStatus {
  const VoiceAudioStatus({required this.playing, required this.completed});
  final bool playing;

  /// 播放到末尾（playerStateStream 的 processingState == completed）
  final bool completed;
}

/// 可注入播放器接口：控制器只依赖此抽象（互斥状态机单测用 fake 实现）
///
/// 只播本地文件（setFilePath），不再直接拉远程流（setUrl）。
abstract class VoiceAudioPlayer {
  Stream<VoiceAudioStatus> get statusStream;
  /// 2.4.13：必须传语音 mid 作为 tag id——桥接层的
  /// customLoad 对无 tag 的源硬转型会抛 TypeError（真机加载即死）。
  Future<Duration?> setFilePath(String path, {required String tagId});
  Future<void> play();
  Future<void> stop();
  Future<void> seek(Duration position);
  Future<void> dispose();
}

/// just_audio 实现（全局播放实例与探测器共用同一实现类）
class JustAudioVoicePlayer implements VoiceAudioPlayer {
  final AudioPlayer _player = AudioPlayer();

  @override
  Stream<VoiceAudioStatus> get statusStream =>
      _player.playerStateStream.map((s) => VoiceAudioStatus(
            playing: s.playing,
            completed: s.processingState == ProcessingState.completed,
          ));

  @override
  Future<Duration?> setFilePath(String path, {required String tagId}) =>
      _player.setAudioSource(taggedFileSource(path, voiceMediaItem(tagId)));

  @override
  Future<void> play() => _player.play();

  @override
  Future<void> stop() => _player.stop();

  @override
  Future<void> seek(Duration position) => _player.seek(position);

  @override
  Future<void> dispose() => _player.dispose();
}

/// 对外暴露的播放状态（消费端 ref.watch(voicePlaybackProvider) 读取）
class VoicePlaybackState {
  const VoicePlaybackState({
    this.playingMid,
    this.playing = false,
    this.loadedSec,
    this.durationRev = 0,
  });

  /// 正在播放的消息媒体 id（null = 空闲复位态）
  final String? playingMid;
  final bool playing;

  /// 当前播放项已加载的时长（秒；chip 在 cachedDuration 缺失时的次级来源）
  final int? loadedSec;

  /// 时长缓存版本号：探测落缓存后 +1，触发 chip 重建刷新显示
  final int durationRev;
}

/// 全局唯一语音播放控制器（Riverpod 单例）
class VoicePlaybackController extends Notifier<VoicePlaybackState> {
  VoiceAudioPlayer? _player;
  StreamSubscription<VoiceAudioStatus>? _statusSub;
  VoiceAudioPlayer? _prober;
  Future<void> _probeChain = Future<void>.value();
  final Map<String, int> _durationCache = <String, int>{};
  bool _busy = false;
  int _generation = 0;
  bool _current(int ticket) => ticket == _generation && ref.mounted;
  final _downloads = <String, Future<String?>>{};

  // ── 可注入点（单测换 fake）────────────────────────────────────────
  VoiceAudioPlayer Function() get playerFactory => JustAudioVoicePlayer.new;

  /// 探测器工厂（第二个实例，与播放实例互不干扰）
  VoiceAudioPlayer Function() get proberFactory => JustAudioVoicePlayer.new;

  /// 媒体地址解析（返回 null 表示无法解析，直接放弃播放/探测）
  Future<String?> Function(String mid) get urlResolver => defaultUrlResolver;

  /// 语音下载器：把 /media/{mid}?preview=true 下载到本地缓存，返回本地文件路径。
  /// 走共享 dio（CookieJar 自动带登录态）；失败抛 VoiceDownloadError（带状态码）。
  Future<String?> Function(String mid) get voiceDownloader =>
      downloadVoiceToCache;

  Future<String?> defaultUrlResolver(String mid) async {
    final base = await ref.read(chatBaseProvider.future);
    return mediaUrl(base, mid);
  }

  // ── 语音缓存（下载落盘 + LRU 裁剪）────────────────────────────────

  /// 语音缓存目录：文档目录/voice_cache（与聊天库、CookieJar 同属持久目录）
  Future<Directory> _voiceCacheDir() async {
    final base = await getApplicationDocumentsDirectory();
    final dir = Directory(
        '${base.path}${Platform.pathSeparator}voice_cache');
    if (!dir.existsSync()) dir.createSync(recursive: true);
    return dir;
  }

  /// 下载语音到本地缓存并返回路径；命中缓存直接返回，不重复下载。
  Future<String?> downloadVoiceToCache(String mid) =>
      _downloads.putIfAbsent(mid, () => _download(mid).whenComplete(() {
        _downloads.remove(mid);
      }));

  Future<String?> _download(String mid) async {
    final dio = await ref.read(dioProvider.future);
    final dir = await _voiceCacheDir();
    final file = File(
        '${dir.path}${Platform.pathSeparator}$mid.m4a');
    if (await file.exists() && await file.length() > 0) return file.path;

    // 完整下载（Dio 全量 GET，无 Range 流式请求——避开中转线 Range 缺陷）
    final r = await dio
        .get('/media/$mid',
            queryParameters: const {'preview': 'true'},
            options: Options(responseType: ResponseType.bytes))
        .timeout(_netTimeout);
    final code = r.statusCode ?? 0;
    final type = (r.headers.value('content-type') ?? '').toLowerCase();
    if (code != 200 || type.startsWith('text/') || type.contains('json')) {
      throw VoiceDownloadError(code);
    }
    final bytes = r.data;
    if (bytes == null || bytes.isEmpty) {
      throw VoiceDownloadError(code, '空响应体');
    }
    final tmp = File('${file.path}.${DateTime.now().microsecondsSinceEpoch}.tmp');
    try {
      await tmp.writeAsBytes(bytes, flush: true);
      await tmp.rename(file.path);
    } finally {
      if (await tmp.exists()) await tmp.delete();
    }
    await _evictVoiceCache(dir);
    return file.path;
  }

  /// LRU 裁剪：保留最近 [_voiceCacheCap] 个，按 mtime 淘汰最旧
  Future<void> _evictVoiceCache(Directory dir) async {
    final files = dir
        .listSync()
        .whereType<File>()
        .where((f) => f.path.endsWith('.m4a'))
        .toList();
    if (files.length <= _voiceCacheCap) return;
    files.sort((a, b) =>
        a.lastModifiedSync().compareTo(b.lastModifiedSync()));
    for (final f in files.take(files.length - _voiceCacheCap)) {
      try {
        await f.delete();
      } catch (_) {
        // 清理失败不阻断播放
      }
    }
  }

  /// 当前 Cookie 头长度（同步读已加载的 mediaCookieHeadersProvider 值；失败/未解析返回 null）
  int? _cookieLen() {
    try {
      final h = ref.read(mediaCookieHeadersProvider).value;
      final c = h?['Cookie'];
      return c?.length;
    } catch (_) {
      return null;
    }
  }

  /// 记录一条失败诊断（仅观测，不改动流程）
  void _recordDiag(String kind, String mid, String? url, Object e) {
    final cookieLen = _cookieLen();
    ref.read(voiceDiagProvider.notifier).record(VoiceDiagRecord(
          ts: DateTime.now(),
          kind: kind,
          mid: mid,
          url: url ?? '(url 解析失败/超时)',
          cookiePresent: cookieLen != null && cookieLen > 0,
          cookieLen: cookieLen ?? 0,
          exception: e.toString(),
          exceptionType: e.runtimeType.toString(),
        ));
  }

  // ── 生命周期 ─────────────────────────────────────────────────────
  @override
  VoicePlaybackState build() {
    ref.onDispose(_teardown);
    return const VoicePlaybackState();
  }

  void _teardown() {
    ++_generation;
    _statusSub?.cancel();
    _statusSub = null;
    _player?.dispose();
    _player = null;
    _prober?.dispose();
    _prober = null;
  }

  // ── 播放互斥 ─────────────────────────────────────────────────────

  /// 点击语音 chip：未播的从头播（若有别的在播，立即打断复位）；
  /// 正在播的 → 停止复位。
  Future<void> toggle(String mid) async {
    if (_busy) return;
    _busy = true;
    final ticket = ++_generation;
    try {
      final cur = state.playingMid;
      if (cur == mid) {
        // 点正在播的：停止复位
        voiceDbg('vp toggle stop-self mid=$mid');
        await _reset();
        return;
      }
      if (cur != null) {
        // A 在播 → 立即 stop + seek(0) + 状态复位，B 从头播
        voiceDbg('vp toggle interrupt from=$cur to=$mid');
        await _reset();
      }
      if (_current(ticket)) await _playFromStart(mid, ticket);
    } finally {
      _busy = false;
    }
  }

  /// 停止并复位（离开聊天页 / 开始录音时调用）
  Future<void> stop() async {
    ++_generation;
    voiceDbg('vp stop enter mid=${state.playingMid}');
    await _reset();
  }

  /// 复位：状态先归零（图标/波形即时回静态），再 stop + seek(0) 归位播放器。
  /// durationRev 必须保留——它承载时长缓存版本，复位不能丢掉 chip 刷新信号。
  Future<void> _reset() async {
    state = VoicePlaybackState(durationRev: state.durationRev);
    final ticket = _generation;
    final p = _player;
    if (p == null) return;
    try {
      // stop/seek 也守超时：挂起同样会卡住调用方的 busy（toggle/stop）
      await p.stop().timeout(_netTimeout);
      if (!_current(ticket)) return;
      await p.seek(Duration.zero).timeout(_netTimeout);
    } catch (e) {
      voiceDbg('vp reset error e=$e');
    }
  }

  Future<void> _playFromStart(String mid, int ticket) async {
    // 2.4.12 条目五：播语音先停歌曲（与歌曲引擎互斥，反向由 song 引擎停语音）
    try {
      await voiceInterruptHook?.call();
    } catch (_) {
      // 互斥钩子失败不应阻断语音播放
    }
    // 抬到 try 外：catch 里记录诊断需要 url
    if (!_current(ticket)) return;
    String? url;
    try {
      url = await urlResolver(mid).timeout(_netTimeout);
      if (!_current(ticket)) return;
      if (url == null) {
        voiceDbg('vp play no-url mid=$mid');
        return;
      }
      // 先下载到本地缓存，再播本地文件（不直接拉远程流）
      final file = await voiceDownloader(mid).timeout(_netTimeout);
      if (!_current(ticket)) return;
      if (file == null) {
        voiceDbg('vp play no-file mid=$mid');
        return;
      }
      final p = _ensurePlayer();
      final d = await p.setFilePath(file, tagId: mid).timeout(_netTimeout);
      if (!_current(ticket)) return;
      await p.seek(Duration.zero).timeout(_netTimeout);
      if (!_current(ticket)) return;
      // 状态先行置为播放（图标/波形即时切换），再驱动真实播放
      state = VoicePlaybackState(
        playingMid: mid,
        playing: true,
        loadedSec: d?.inSeconds,
        durationRev: state.durationRev,
      );
      voiceDbg('vp play begin mid=$mid sec=${d?.inSeconds} file=$file');
      // just_audio 的 play Future 在暂停或结束时才完成，不能用加载超时限制语音长度。
      unawaited(p.play().catchError((Object error) {
        if (_current(ticket) && state.playingMid == mid) _playError(mid, url, error);
      }));
    } catch (e) {
      if (_current(ticket)) _playError(mid, url, e);
    }
  }

  void _playError(String mid, String? url, Object error) {
    _recordDiag('play', mid, url, error);
    state = VoicePlaybackState(durationRev: state.durationRev);
    ref.read(chatToastProvider.notifier)
        .show('语音播放失败，请稍后再试', tone: ChatToastTone.error);
  }

  VoiceAudioPlayer _ensurePlayer() {
    var p = _player;
    if (p == null) {
      p = playerFactory();
      _player = p;
      _statusSub = p.statusStream.listen(_onStatus);
    }
    return p;
  }

  /// 播放器状态回调：播完（completed）→ 自动复位到未播放态
  void _onStatus(VoiceAudioStatus s) {
    if (!s.completed) return;
    voiceDbg('vp completed mid=${state.playingMid}');
    state = VoicePlaybackState(durationRev: state.durationRev);
  }

  // ── 时长探测（专用实例 + 串行队列，绝不 play）────────────────────

  /// 探测 [mid] 的时长（秒）并落缓存；串行队列保证探测器独占复用。
  /// 已有缓存直接返回；探测期间当前播放不受任何影响。
  Future<int?> prefetchDuration(String mid) {
    final result = _probeChain.then((_) => _probeOnce(mid));
    // 吞掉异常防断链（_probeOnce 内部已兜底，这里只是双保险）
    _probeChain = result.then<void>((_) {}, onError: (_) {});
    return result;
  }

  Future<int?> _probeOnce(String mid) async {
    if (!ref.mounted) return null;
    final cached = _durationCache[mid];
    if (cached != null) return cached;
    // 抬到 try 外：catch 里记录诊断需要 url
    String? url;
    try {
      url = await urlResolver(mid).timeout(_netTimeout);
      if (!ref.mounted) return null;
      if (url == null) {
        voiceDbg('vp prefetch skip mid=$mid (no url)');
        return null;
      }
      // 先下载到本地缓存，再从本地文件读时长（不直接拉远程流）
      final file = await voiceDownloader(mid).timeout(_netTimeout);
      if (file == null) {
        voiceDbg('vp prefetch no-file mid=$mid');
        return null;
      }
      if (!ref.mounted) return null;
      final prober = _ensureProber();
      voiceDbg('vp prefetch begin mid=$mid file=$file');
      final d = await prober.setFilePath(file, tagId: mid).timeout(_netTimeout);
      if (!ref.mounted) return null;
      final sec = d?.inSeconds ?? 0;
      _durationCache[mid] = sec;
      voiceDbg('vp prefetch done mid=$mid sec=$sec');
      // 版本号 +1：通知 chip 刷新时长显示
      state = VoicePlaybackState(
        playingMid: state.playingMid,
        playing: state.playing,
        loadedSec: state.loadedSec,
        durationRev: state.durationRev + 1,
      );
      return sec;
    } catch (e) {
      voiceDbg('vp prefetch error mid=$mid e=$e');
      if (!ref.mounted) return null;
      _recordDiag('prefetch', mid, url, e);
      return null;
    }
  }

  VoiceAudioPlayer _ensureProber() {
    var p = _prober;
    if (p == null) {
      p = proberFactory();
      _prober = p;
    }
    return p;
  }

  /// 已缓存的时长（秒；未探测过返回 null）
  int? cachedDuration(String mid) => _durationCache[mid];
}

final voicePlaybackProvider =
    NotifierProvider<VoicePlaybackController, VoicePlaybackState>(
        VoicePlaybackController.new);
