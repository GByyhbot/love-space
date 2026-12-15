part of 'music_page.dart';

Map<String, dynamic> auditionRequest(Map<String, dynamic> source) => {
  for (final k in ['title', 'artist', 'provider', 'song_id', 'src', 'art'])
    k: (source[k] ?? '').toString(),
  'dur': (int.tryParse('${source['dur']}') ?? 0).clamp(0, 3600),
};

extension _RepairMusic on _MusicPageState {
  void _notice(String message, {bool error = false}) {
    if (!mounted) return;
    ref
        .read(chatToastProvider.notifier)
        .show(
          message,
          tone: error ? ChatToastTone.error : ChatToastTone.success,
        );
  }

  Future<void> _fileInfo(TogetherRecord record) async {
    try {
      final dio = await ref.read(api.dioProvider.future);
      final info = api.readPayload<Map>(
        await dio.get('/api/music/library/${record.id}'),
      );
      if (!mounted) return;
      final seconds = (info['duration'] as num?)?.round() ?? 0;
      final size = (info['size'] as num?) ?? 0;
      final fields = {
        '文件名': info['name'] == '' ? '尚未下载' : info['name'],
        '格式': info['mime'] == '' ? '未知' : info['mime'],
        '文件大小': size > 0 ? '${(size / 1048576).toStringAsFixed(2)} MB' : '未知',
        '时长': seconds > 0 ? musicTime(Duration(seconds: seconds)) : '尚未读取',
        '来源': info['provider'],
        '状态': info['exists'] == true ? '原曲可用' : '未找到本地原曲',
      };
      await showFormSheet(
        context,
        title: '歌曲文件信息',
        saveLabel: '完成',
        onSave: (close, _) => close(),
        builder: (_) => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final e in fields.entries)
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(e.key),
                subtitle: SelectableText('${e.value}'),
              ),
          ],
        ),
      );
    } catch (e) {
      _notice(api.errorDetail(e), error: true);
    }
  }

  Future<void> _repair(
    TogetherRecord record, {
    Map<String, dynamic>? online,
  }) async {
    if (_preparing) return;
    _preparing = true;
    final original = librarySong(record);
    final scope = ref.read(api.sessionScopeProvider);
    final user = ref.read(authProvider.notifier).me?.user.id ?? '';
    final engine = ref.read(songPlaybackProvider.notifier);
    bool active() => mounted && ref.read(api.sessionScopeProvider) == scope;
    String mid = '';
    try {
      final dio = await ref.read(api.dioProvider.future);
      final info = api.readPayload<Map>(
        await dio.get('/api/music/library/${record.id}'),
      );
      if (!active()) return;
      if (record.updated > 0 && info['updated'] != record.updated) {
        await ref.read(togetherControllerProvider.notifier).load();
        _notice('歌曲已更新，请重新选择', error: true);
        return;
      }
      String label;
      Map<String, dynamic> meta = {};
      if (online == null) {
        final pick = await FilePicker.platform.pickFiles(
          type: FileType.custom,
          allowedExtensions: _musicUploadExts,
          withData: true,
        );
        final file = pick?.files.single;
        if (file == null || !active()) return;
        final bytes = file.bytes;
        if (bytes == null ||
            bytes.isEmpty ||
            bytes.length > _musicUploadMaxBytes) {
          _notice('请选择不超过 20 MB 的有效音频', error: true);
          return;
        }
        final problem = validateUploadFile(file.name, bytes.length);
        if (problem != null) {
          _notice(problem, error: true);
          return;
        }
        label = file.name;
        _notice('正在准备试听文件');
        mid = await uploadChatMedia(dio, file.name, bytes);
      } else {
        _notice('正在重新获取音频，原曲暂时保留');
        final data = api.readPayload<Map>(
          await dio.post(
            '/api/music/audition',
            data: auditionRequest(online),
            options: Options(receiveTimeout: const Duration(seconds: 100)),
          ),
        );
        mid = data['mid'] as String;
        meta = Map<String, dynamic>.from(data['song']);
        label = [
          meta['title'],
          meta['artist'],
          meta['provider'],
        ].where((v) => v != null && v != '').join(' · ');
      }
      if (!active() || mid.isEmpty) return;
      final preview = SongItem(title: label, artist: '试听中', mid: mid);
      final failure = await engine.playQueue([preview], 0);
      if (!active()) return;
      if (failure != null ||
          ref.read(songPlaybackProvider).current?.mid != mid) {
        _notice(failure ?? '试听已中断，原曲未改动', error: true);
        return;
      }
      if (!mounted) return;
      var confirmed = false;
      final saved = await showFormSheet(
        context,
        title: '试听后替换',
        saveLabel: '确认替换',
        cancelLabel: '保留原曲',
        onSave: (_, _) {},
        builder: (set) => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '当前歌曲 · ${original.title}',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 12),
            Text('试听版本 · $label'),
            const SizedBox(height: 10),
            Consumer(
              builder: (context, ref, _) {
                final state = ref.watch(songPlaybackProvider);
                final same = state.current?.mid == mid;
                return OutlinedButton.icon(
                  onPressed: () async {
                    if (same && state.error == null) {
                      await engine.toggle();
                    } else {
                      await engine.playQueue([preview], 0);
                    }
                  },
                  icon: Icon(
                    same && state.playing
                        ? Icons.pause_rounded
                        : Icons.play_arrow_rounded,
                  ),
                  label: Text(same && state.playing ? '暂停试听' : '播放试听'),
                );
              },
            ),
            const Text('替换音频后，原有歌名、歌手和收藏保留。引用这份音频的聊天和动态也将播放新版本。'),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('我已试听，确认版本正确'),
              value: confirmed,
              onChanged: (v) => set(() => confirmed = v == true),
            ),
          ],
        ),
        asyncSave: () async {
          if (!active()) return false;
          final now = ref.read(songPlaybackProvider);
          if (!confirmed ||
              now.current?.mid != mid ||
              now.error != null ||
              now.loading) {
            _notice('请先试听并勾选确认', error: true);
            return false;
          }
          try {
            final result = api.readPayload<Map>(
              await dio.post(
                '/api/music/library/${record.id}/replace',
                data: {
                  'mid': mid,
                  'updated': info['updated'],
                  for (final key in ['provider', 'song_id', 'src', 'art'])
                    if (meta[key] != null) key: meta[key],
                },
              ),
            );
            if (!active()) return true;
            try {
              await clearSongCache(original.mid);
              final id = 'mid:${result['mid']}';
              final prefs = await SharedPreferences.getInstance();
              final key = 'music.favorites.$user';
              final favorites = (prefs.getStringList(key) ?? []).toSet();
              if (original.identity != id &&
                  favorites.remove(original.identity)) {
                favorites.add(id);
                await prefs.setStringList(key, favorites.toList());
              }
              if (original.identity != id) {
                final oldLocalLrc = prefs.getString('lyrics.$user.${original.identity}');
                if (oldLocalLrc != null) {
                  await prefs.setString('lyrics.$user.$id', oldLocalLrc);
                  await prefs.remove('lyrics.$user.${original.identity}');
                }
              }
              for (final ident in {original.identity, id}) {
                await prefs.remove('lyrics.auto.$ident');
                await prefs.remove('lyrics.auto.$ident.trans');
              }
            } catch (_) {
              _notice('音频已替换，请检查本机收藏和歌词缓存', error: true);
            }
            if (active()) ref.invalidate(musicFavoritesProvider(user));
            return true;
          } catch (e) {
            _notice(api.errorDetail(e), error: true);
            return false;
          }
        },
      );
      if (active() && saved == true) {
        await ref.read(togetherControllerProvider.notifier).load();
        _notice('已替换音频');
      }
    } catch (e) {
      _notice(api.errorDetail(e), error: true);
    } finally {
      _preparing = false;
      if (mid.isNotEmpty) {
        try {
          if (ref.read(songPlaybackProvider).current?.mid == mid) {
            await engine.stop();
          }
        } catch (_) {}
        await clearSongCache(mid);
      }
    }
  }
}
