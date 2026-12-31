/// 应用版本号：与 `pubspec.yaml` 的 `version:` 保持一致（有测试守护）。
const String kAppVersion = '1.7.4';

/// 关于页的官方网站。
const String kOfficialWebsiteUrl = 'https://yagami-hue.github.io/MisaTV/';

/// 关于页和检查更新共用的开源仓库。
const String kGithubRepo = 'yagami-hue/MisaTV';
const String kGithubRepoUrl = 'https://github.com/$kGithubRepo';

/// 更新弹窗里的「网盘下载」地址。
const String kUpdateNetdiskUrl =
    'https://1824896562.share.123pan.cn/123pan/syh2jv-wt26h?pwd=Misa#';

/// release 页面（下载不到资产时的兜底）。
const String kReleasesUrl = '$kGithubRepoUrl/releases/latest';

/// 关于页应指向当前安装版本，后续发版后仍能查看这一版的说明。
const String kVersionNotesUrl = '$kGithubRepoUrl/releases/tag/v$kAppVersion';
