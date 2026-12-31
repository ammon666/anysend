/// 应用版本：必须与 pubspec.yaml 的 version 保持一致。
/// CI 会校验，不一致时构建直接失败，避免出现「客户端自认为的版本号和真实包不符」。
const String kAppVersion = '1.1.14';
const int kAppBuild = 25;

/// 形如 1.1.0+11，用于界面展示
String get kAppVersionLabel => '$kAppVersion+$kAppBuild';
