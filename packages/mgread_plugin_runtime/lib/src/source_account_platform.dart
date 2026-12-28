/// Platforms with a host for source account sessions.
bool supportsSourceAccountPlatform(String operatingSystem) =>
    const {'android', 'windows', 'ohos'}.contains(operatingSystem);
