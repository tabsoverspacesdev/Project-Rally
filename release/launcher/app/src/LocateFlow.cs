// "Locate a game": the folder dialog must not open inside the WebView2 message
// handler. A modal dialog there runs a nested message loop inside a WebView2 event,
// which WebView2 doesn't support (its threading docs say to post the dialog for
// later). So the handler only posts the work, and the dialog opens after the
// handler has returned. Kept apart from MainForm so a console test can check the order.
using System;

namespace CoopLauncher
{
    internal static class LocateFlow
    {
        // post:     queues work on the UI thread to run after the current event (Control.BeginInvoke)
        // pick:     shows the folder dialog; returns null if the player cancels
        // cancel:   replies to the page that nothing was picked
        // locate:   checks the picked folder (runs off the UI thread)
        public static void Start(Action<Action> post, Func<string> pick, Action cancel, Action<string> locate)
        {
            post(() =>
            {
                string folder = pick();
                if (folder == null) cancel();
                else locate(folder);
            });
        }
    }
}
