// Self-hosted (global) Renovate configuration. The repository's own settings
// are in .github/renovate.json. Run with:
//   RENOVATE_CONFIG_FILE=.github/renovate/config.js renovate
module.exports = {
  platform: "github",
  repositories: ["xataio/postgres-images"],
  onboarding: false,
  // Same commit identity that the frontend repository uses. Keep it, because
  // Renovate stops updating a branch whose last commit has a different author.
  gitAuthor: "Xata Bot 🦋 <xata-bot@users.noreply.github.com>",
  // The token belongs to the app, so Renovate must also find the open PRs
  // that xata-bot authored.
  ignorePrAuthor: true,
  requireConfig: "required",
  // postUpgradeTasks only run commands that match one of these patterns.
  allowedCommands: ["^python3 \\.github/renovate/post-upgrade\\.py$"],
};
