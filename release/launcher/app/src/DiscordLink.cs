// The Discord invite link (TASK-302). The URL comes only from the launcher's config
// (launcher.json, "discordInvite"); nothing is built in. While it is empty or not an invite
// in one of the two forms below, the page shows no link at all.
using System.Text.RegularExpressions;

namespace CoopLauncher
{
    internal static class DiscordLink
    {
        // https://discord.gg/<code> or https://discord.com/invite/<code>, code 2-32 of A-Z a-z 0-9 -.
        // Nothing else: no other host, scheme, port, user, path, query or fragment.
        static readonly Regex Invite = new Regex(@"\Ahttps://(discord\.gg/|discord\.com/invite/)[A-Za-z0-9-]{2,32}\z", RegexOptions.CultureInvariant);

        // The invite to open, or null when the setting is empty or not an invite.
        public static string Valid(string url)
        {
            if (url == null) return null;
            url = url.Trim();
            return Invite.IsMatch(url) ? url : null;
        }
    }
}
