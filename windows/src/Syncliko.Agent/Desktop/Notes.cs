using System.Security;
using System.Text;

namespace Syncliko.Agent;

/// <param name="Key">What pressing it reports.</param>
readonly record struct Button(string Key, string Label);

/// <summary>A notification.</summary>
/// <param name="Stays">Until it's answered.</param>
sealed record Note(string Id, string Title, string Body, IReadOnlyList<Button> Buttons, bool Stays = false);

/// <summary>Notifications as Windows wants them (toasts), and the answers as they come back.</summary>
static class Toast
{
    public static string Xml(Note n)
    {
        var s = new StringBuilder();
        s.Append("<toast launch=\"").Append(Clean(Argument(n.Id, ""))).Append('"');
        // Windows honours "reminder" only for notifications that have a button.
        if (n.Stays) s.Append(n.Buttons.Count > 0 ? " scenario=\"reminder\"" : " duration=\"long\"");
        s.Append("><visual><binding template=\"ToastGeneric\"><text hint-maxLines=\"2\">").Append(Clean(n.Title)).Append("</text>");
        if (n.Body.Length > 0) s.Append("<text>").Append(Clean(n.Body)).Append("</text>");
        s.Append("</binding></visual>");
        if (n.Buttons.Count > 0)
        {
            s.Append("<actions>");
            foreach (var b in n.Buttons) s.Append("<action content=\"").Append(Clean(b.Label)).Append("\" arguments=\"").Append(Clean(Argument(n.Id, b.Key))).Append("\"/>");
            s.Append("</actions>");
        }
        return s.Append("</toast>").ToString();
    }

    /// <summary>In place of a key: somebody has swept the notification away.</summary>
    public const string Dismissed = "-";

    static string Argument(string id, string key) => $"{id} {key}";

    /// <summary>The id of the notification and the key of the button; an empty key for a click beside the buttons.</summary>
    public static (string Id, string Key)? Parse(string? arguments) => arguments?.Split(' ') is [var id, var key] ? (id, key) : null;

    /// <summary>Names and texts come from other devices. Some characters aren't allowed in XML at all, not even escaped.</summary>
    static string Clean(string text)
    {
        var s = new StringBuilder(text.Length);
        foreach (var r in text.EnumerateRunes()) if (r.Value is '\n' or '\t' or >= 0x20 and not (0xfffe or 0xffff)) s.Append(r.ToString());
        return SecurityElement.Escape(s.ToString());
    }
}
