// Fixed lists the games use. Everything else (which games are installed, their art,
// their settings) comes from the launcher at run time.
window.LAUNCHER_DATA = {
  // The game's own language list (all/i18n.lua:8), shown by each language's own name.
  locales: [
    ["en", "English"], ["de", "Deutsch"], ["es", "Español"], ["fr", "Français"],
    ["pt", "Português"], ["ru", "Русский"], ["ja", "日本語"], ["ko", "한국어"],
    ["zh-Hans", "中文 (简体)"], ["zh-Hant", "中文 (繁體)"],
  ],
  // Used only if the launcher can't list the monitor's modes.
  fallbackResolutions: [
    [1024, 768], [1280, 720], [1280, 800], [1366, 768], [1600, 900], [1920, 1080],
  ],
};
