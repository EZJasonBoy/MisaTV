/// 应用版本号：与 `pubspec.yaml` 的 `version:` 保持一致（有测试守护）。
const String kAppVersion = '1.7.1';

/// 检查更新走的仓库。
const String kGithubRepo = 'yagami-hue/MisaTV';

/// 更新弹窗里的「网盘下载」地址。
const String kUpdateNetdiskUrl =
    'https://1824896562.share.123pan.cn/123pan/syh2jv-wt26h?pwd=Misa#';

/// release 页面（下载不到资产时的兜底）。
const String kReleasesUrl = 'https://github.com/$kGithubRepo/releases/latest';

/// 关于页应指向当前安装版本，后续发版后仍能查看这一版的说明。
const String kVersionNotesUrl =
    'https://github.com/$kGithubRepo/releases/tag/v$kAppVersion';
