import 'package:flutter/material.dart';

import '../../services/party/syncplay_endpoint.dart';
import '../../services/party/watch_party.dart';
import '../../state/app_state.dart';

/// 一起看的房间管理：建房 / 加入 / 查看 / 退出。
///
/// 走 Syncplay 公共服务器，所以跨网也能用，不需要穿透、不需要装额外软件。
/// 房间**只同步进度**，不传播放地址 —— 网盘直链绑定房主的登录态，
/// 传过去观众也放不了，这一点必须在界面上说清楚，不能让用户以为
/// 「加进房间就能看」。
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

class _EntryView extends StatelessWidget {
  const _EntryView({required this.app, required this.party});

  final AppState app;
  final WatchPartyService party;

  Future<void> _host(BuildContext context) async {
    final messenger = ScaffoldMessenger.of(context);
    try {
      await party.startHost();
      messenger.showSnackBar(
        SnackBar(content: Text('房间已创建：${party.roomCode}')),
      );
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('创建房间失败：$e')));
    }
  }

  Future<void> _join(BuildContext context) async {
    final messenger = ScaffoldMessenger.of(context);
    final room = TextEditingController();
    final nickname = TextEditingController(text: party.myName);
    final endpoint = TextEditingController(text: defaultSyncPlayEndpoint);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('加入一起看'),
        content: SizedBox(
          width: 460,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: room,
                autofocus: true,
                textCapitalization: TextCapitalization.characters,
                decoration: const InputDecoration(
                  labelText: '房间名',
                  hintText: '向房主要 MisaTV-XXXXXX',
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: nickname,
                decoration: const InputDecoration(
                  labelText: '你的昵称',
                  helperText: '会显示在房间里，方便房主认出你',
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: endpoint,
                decoration: const InputDecoration(
                  labelText: 'Syncplay 服务器',
                  helperText: '默认官方服务器；与房主不一致时连不上',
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
    final roomName = room.text.trim();
    final name = nickname.text.trim();
    final server = endpoint.text.trim();
    room.dispose();
    nickname.dispose();
    endpoint.dispose();
    if (confirmed != true) return;
    try {
      await party.join(endPoint: server, room: roomName, nickname: name);
      messenger.showSnackBar(
        const SnackBar(content: Text('已加入房间，打开播放器即可同步进度')),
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
          '通过 Syncplay 公共服务器跨网同步播放进度，同一房间的人一起播放 / 暂停 / 拖动。'
          '不需要内网穿透，也不需要安装其他软件。',
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
            height: 1.5,
          ),
        ),
        const SizedBox(height: 10),
        _notice(theme),
        const SizedBox(height: 8),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.add_rounded),
          title: const Text('创建房间'),
          subtitle: const Text('生成房间名，发给朋友一起加入'),
          trailing: const Icon(Icons.chevron_right_rounded),
          onTap: () => _host(context),
        ),
        const Divider(height: 12),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.login_rounded),
          title: const Text('加入房间'),
          subtitle: const Text('输入房主给你的房间名'),
          trailing: const Icon(Icons.chevron_right_rounded),
          onTap: () => _join(context),
        ),
      ],
    );
  }

  /// 必须显式告知：房间不共享资源。
  Widget _notice(ThemeData theme) {
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        color: theme.colorScheme.tertiaryContainer.withValues(alpha: 0.35),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            Icons.info_outline_rounded,
            size: 18,
            color: theme.colorScheme.tertiary,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '房间只同步进度，不共享片源：每个人都要能自己播同一部片。'
              '网盘源（夸克 / UC / 百度 / 115）的直链绑定各自账号，无法跨设备一起看；'
              '公开直链与部分需要 Referer 的源通常可以。',
              style: theme.textTheme.labelSmall?.copyWith(
                color: theme.colorScheme.onSurface.withValues(alpha: 0.72),
                height: 1.5,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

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
            width: 84,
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
        _row(theme, '服务器', party.endPointText),
        _row(theme, '房间名', party.roomCode),
        if (party.currentFileName.isNotEmpty)
          _row(theme, '正在看', party.currentFileName),
        if (remote != null)
          _row(
            theme,
            '对方进度',
            '${_fmt(remote.position)} · ${remote.paused ? '暂停' : '播放'}'
                '${remote.setBy.isEmpty ? '' : '（${remote.setBy}）'}',
          ),
        if (remote != null && remote.rtt > 0)
          _row(theme, '网络延迟', '${(remote.rtt * 1000).round()} ms'),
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
        const SizedBox(height: 10),
        Text(
          party.hosting
              ? '把服务器地址、房间名和你的昵称发给朋友，让他们在这里「加入房间」。'
              : '打开播放器播房主正在看的那部片，进度会自动跟随。'
                    '房间不共享片源，你需要自己也有这部片。',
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

  String _fmt(double seconds) {
    final total = seconds.round();
    final h = total ~/ 3600;
    final m = (total % 3600) ~/ 60;
    final s = total % 60;
    String two(int v) => v.toString().padLeft(2, '0');
    return h > 0 ? '${two(h)}:${two(m)}:${two(s)}' : '${two(m)}:${two(s)}';
  }
}
