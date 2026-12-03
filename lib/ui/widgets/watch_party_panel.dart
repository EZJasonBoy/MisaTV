import 'package:flutter/material.dart';

import '../../services/party/watch_party.dart';
import '../../state/app_state.dart';

/// 「一起看」的房间管理：建房 / 加入 / 查看 / 退出。
///
/// 从播放器移到这里的原因：建房与加入都与「正在播什么」无关，房间本身
/// 是一个局域网状态（房主广播、观众轮询）。放在播放器里时，用户为了组队
/// 必须先随便打开一个播放器，等于把「组队」和「开播」绑死。
///
/// 播放器现在只做跟随：房主的进度广播与观众的进度校正仍在播放器里，
/// 房间的建立与解散归这里。
class WatchPartyPanel extends StatelessWidget {
  const WatchPartyPanel({super.key, required this.app});

  final AppState app;

  @override
  Widget build(BuildContext context) {
    final party = app.watchParty;
    return ListenableBuilder(
      listenable: party,
      builder: (context, _) {
        if (party.active) return _RoomView(app: app, party: party);
        return _EntryView(app: app, party: party);
      },
    );
  }
}

/// 未组队：创建房间 / 加入房间。
class _EntryView extends StatelessWidget {
  const _EntryView({required this.app, required this.party});

  final AppState app;
  final WatchPartyService party;

  Future<void> _host(BuildContext context) async {
    final messenger = ScaffoldMessenger.of(context);
    try {
      final code = await party.startHost();
      messenger.showSnackBar(SnackBar(content: Text('房间已创建：$code')));
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('创建房间失败：$e')));
    }
  }

  Future<void> _join(BuildContext context) async {
    final messenger = ScaffoldMessenger.of(context);
    final url = TextEditingController();
    final code = TextEditingController();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('加入一起看'),
        content: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: url,
                autofocus: true,
                decoration: const InputDecoration(
                  labelText: '房主地址',
                  hintText: '192.168.1.10:9979',
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: code,
                textCapitalization: TextCapitalization.characters,
                decoration: const InputDecoration(
                  labelText: '房间码',
                  hintText: '6 位字母数字',
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('加入'),
          ),
        ],
      ),
    );
    final target = url.text.trim();
    final room = code.text.trim();
    url.dispose();
    code.dispose();
    if (confirmed != true) return;
    try {
      await party.join(baseUrl: target, code: room);
      messenger.showSnackBar(
        const SnackBar(content: Text('已加入房间，打开播放器后会跟随房主')),
      );
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('加入失败：$e')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '同一 Wi-Fi 下与家人朋友同步追剧：房主控制进度，其他人自动跟随。'
          '建房与加入都在这里完成，不需要先打开播放器。',
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
            height: 1.5,
          ),
        ),
        const SizedBox(height: 8),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.add_rounded),
          title: const Text('创建房间'),
          subtitle: const Text('本机作为房主，生成房间码；房间在播放器关闭后仍然保留'),
          trailing: const Icon(Icons.chevron_right_rounded),
          onTap: () => _host(context),
        ),
        const Divider(height: 12),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.login_rounded),
          title: const Text('加入房间'),
          subtitle: const Text('输入房主地址与房间码'),
          trailing: const Icon(Icons.chevron_right_rounded),
          onTap: () => _join(context),
        ),
      ],
    );
  }
}

/// 已在房间里：显示房间码 / 地址 / 正在看，并提供退出。
class _RoomView extends StatelessWidget {
  const _RoomView({required this.app, required this.party});

  final AppState app;
  final WatchPartyService party;

  Widget _row(ThemeData theme, String label, String value) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 76,
            child: Text(
              label,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
              ),
            ),
          ),
          Expanded(
            child: SelectableText(
              value.isEmpty ? '—' : value,
              style: theme.textTheme.bodyMedium,
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final remote = party.remote;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _row(theme, '身份', party.hosting ? '房主' : '观众'),
        _row(theme, '房间码', party.roomCode),
        if (party.hosting)
          _row(
            theme,
            '本机地址',
            party.hostAddresses.isEmpty
                ? party.hostUrl
                : party.hostAddresses.join('、'),
          )
        else ...[
          _row(
            theme,
            '房主',
            party.hostName.isEmpty ? party.hostUrl : party.hostName,
          ),
          if (remote != null)
            _row(
              theme,
              '正在看',
              '${remote.title}${remote.episodeName.isEmpty ? '' : ' · ${remote.episodeName}'}',
            ),
          if (party.lastError.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                party.lastError,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
            ),
        ],
        const SizedBox(height: 10),
        Text(
          party.hosting
              ? '把上面的地址与房间码发给朋友，让他们在这里「加入房间」。'
                    '本机打开播放器即开始同步；关闭播放器不会解散房间。'
              : '打开播放器并播放房主正在看的那部片子即可自动跟随。',
          style: theme.textTheme.labelSmall?.copyWith(
            color: theme.colorScheme.onSurface.withValues(alpha: 0.55),
            height: 1.5,
          ),
        ),
        const SizedBox(height: 12),
        Align(
          alignment: Alignment.centerLeft,
          child: OutlinedButton.icon(
            onPressed: () {
              party.leave();
              ScaffoldMessenger.of(context)
                  .showSnackBar(const SnackBar(content: Text('已退出一起看')));
            },
            icon: const Icon(Icons.logout_rounded),
            label: const Text('退出房间'),
          ),
        ),
      ],
    );
  }
}
