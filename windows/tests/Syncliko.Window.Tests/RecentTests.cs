using System.Text.Json.Nodes;
using Syncliko.Client;

public class RecentTests
{
    static string Clip(string id, string text = "", string more = "") => $$"""{"id":"{{id}}","kind":"text","mime":"text/plain","secret":false,"size":1,"at":0,"sent":true,"pinned":false,"preview":"{{(text.Length > 0 ? text : id)}}","file":"/none/{{id}}"{{more}}}""";
    static string List(string clips, string more = "\"limit\":30,\"hides\":true,\"shortcut\":\"Win+Alt+V\",\"refused\":false,\"removed\":0,\"paused\":false,\"alone\":false") => $$"""{"is":"recent","clips":[{{clips}}],{{more}}}""";

    sealed class Panel(FakeAgent agent) : IPanel
    {
        /// <summary>What happened, and how much the agent had been asked by then.</summary>
        public List<string> Seen = [];
        public Task GiveBack() { Seen.Add($"back {agent.Asked.Count(a => a.Contains("pick"))}"); return Task.CompletedTask; }
        public void Close() => Seen.Add("closed");
    }

    /// <summary>With an agent that shows what `list` says for a search.</summary>
    static void With(Func<string, string> list, Func<FakeAgent, RecentModel, Panel, Task> test, bool isPanel = true) => OneThread.Run(async () =>
    {
        Texts.Russian = false;
        await using var agent = new FakeAgent();
        agent.Answer = a => (string)a["do"]! == "recent" ? [list((string?)a["search"] ?? "")] : ["""{"is":"ok"}"""];
        var panel = new Panel(agent);
        var m = new RecentModel(agent.Client(), _ => panel.Seen.Add("page"), isPanel ? panel : null) { Pause = TimeSpan.FromMilliseconds(5) };
        await m.Start();
        await test(agent, m, panel);
    });

    static string[] Told(FakeAgent a) => [.. a.Asked.Where(x => !x.Contains("\"recent\""))];

    [Fact]
    public void KeysInThePanel() => With(s => s == "b" ? List(Clip("b")) : List($"{Clip("a")},{Clip("b")},{Clip("c")}"), async (agent, m, panel) =>
    {
        Assert.Equal("a", m.Selected!.Id);
        Assert.True(m.Clips[0].ShowsActions && !m.Clips[1].ShowsActions && !m.Clips[0].ShowsKeys && m.Clips[1].ShowsKeys);
        await m.Move(-1);
        Assert.Equal("a", m.Selected!.Id);
        await m.Move(1); await m.Move(1); await m.Move(1);
        Assert.Equal("c", m.Selected!.Id);
        await m.Next(); // around
        Assert.Equal("a", m.Selected!.Id);
        // Faster than the search
        m.Query = "b";
        await m.PickSelected();
        Assert.Equal(["back 0"], panel.Seen); // the keyboard first, then the paste
        Assert.Equal(["""{"do":"pick","id":"b","paste":true}"""], Told(agent));
        Assert.False(m.Escape());
        await m.Move(1);
        await m.PickSelected(paste: false);
        Assert.Equal("closed", panel.Seen.Last());
        Assert.Equal("""{"do":"pick","id":"b","paste":false}""", Told(agent).Last());
        await m.PickNumber(3);
        Assert.Equal("""{"do":"pick","id":"c","paste":true}""", Told(agent).Last());
        await m.PickNumber(4);
        Assert.Equal(3, Told(agent).Length);
        Assert.True(m.Escape());
        await m.PinSelected();
        Assert.Equal("""{"do":"pin","on":true,"id":"b"}""", Told(agent).Last());
    });

    [Fact]
    public void TheSelectionStaysWhereItIs()
    {
        var clips = "a b c d".Split(' ').ToList();
        With(_ => List(string.Join(',', clips.Select(c => Clip(c)))), async (agent, m, _) =>
        {
            await m.Move(1);
            // Something new comes on top
            clips.Insert(0, "new");
            await m.Refresh();
            Assert.Equal("b", m.Selected!.Id);
            // The selected one goes: the next takes its place, so several can go one after another
            var answer = agent.Answer;
            agent.Answer = a => { if ((string)a["do"]! == "forget") clips.Remove((string)a["ids"]![0]!); return answer(a); };
            await m.DeleteSelected();
            Assert.Equal("c", m.Selected!.Id);
            await m.DeleteSelected();
            Assert.Equal("d", m.Selected!.Id);
            await m.DeleteSelected();
            Assert.Equal("a", m.Selected!.Id);
            clips.Clear();
            await m.Refresh();
            Assert.True(m.IsEmpty && m.Selected is null);
            Assert.Equal(Texts.RecentEmpty, m.EmptyText);
            clips.Add("x");
            await m.Refresh();
            Assert.Equal("x", m.Selected!.Id);
        });
    }

    [Fact]
    public void Secrets()
    {
        var file = Path.GetTempFileName();
        File.WriteAllText(file, "hunter2\nand more");
        With(_ => List($"{Clip("s").Replace("\"secret\":false", "\"secret\":true").Replace("\"preview\":\"s\"", "\"preview\":\"\"").Replace("/none/s", file.Replace("\\", "\\\\"))},{Clip("t")}"), async (_, m, _) =>
        {
            var s = m.Clips[0];
            Assert.True(s.IsHidden && s.IsSecret);
            Assert.Equal("Password or code", s.Title);
            m.ShowsPreview = true;
            await m.LoadPreview();
            Assert.Equal((true, ""), (m.IsPreviewHidden, m.PreviewText));
            await s.SetRevealed(true);
            Assert.Equal("hunter2 and more", s.Title);
            await m.LoadPreview();
            Assert.Equal((false, "hunter2\nand more"), (m.IsPreviewHidden, m.PreviewText));
            Assert.EndsWith("Characters: 16", m.PreviewNote);
            await m.Start(); // opened again
            Assert.True(m.Clips[0].IsHidden);
        });
        File.Delete(file);
    }

    [Fact]
    public void ThePage()
    {
        var more = "\"limit\":0,\"hides\":false,\"shortcut\":\"\",\"refused\":true,\"removed\":2,\"paused\":false,\"alone\":false";
        With(_ => List(Clip("a", "https://example.com/a", ",\"peer\":\"Mac\"").Replace("\"kind\":\"text\"", "\"kind\":\"url\"") + "," + Clip("b", more: ",\"excerpt\":\"…the words\"") + "," + Clip("c").Replace("\"kind\":\"text\"", "\"kind\":\"image\""), more), async (agent, m, panel) =>
        {
            Assert.Null(m.Selected);
            Assert.Equal(["example.com/a", "…the words", "Image · 1 B"], m.Clips.Select(c => c.Title));
            Assert.StartsWith("To Mac · ", m.Clips[0].Note);
            Assert.True(m.Clips[0].CanOpen && !m.Clips[1].CanOpen && m.Clips.All(c => c.ShowsActions && !c.ShowsKeys));
            Assert.Equal(("", "/none/c"), (m.Clips[0].Thumbnail, m.Clips[2].Thumbnail));
            Assert.Equal((Texts.RecentOff, true, true, "Removed: 2"), (m.Footnote, m.CanUndo, m.CanClear, m.UndoText));
            Assert.Equal((0, 3, Texts.ShortcutRefused), (m.LimitIndex, m.ShortcutIndex, m.ShortcutNote));
            m.LimitIndex = 2;
            m.ShortcutIndex = 1;
            m.Hides = true;
            await OneThread.Until(() => Told(agent).Length == 3);
            Assert.Equal(["""{"do":"keep","hides":true}""", """{"do":"keep","limit":100}""", """{"do":"keep","shortcut":"Ctrl\u002BAlt\u002BV"}"""], Told(agent).Order());
            m.Clips[1].Take();
            await OneThread.Until(() => m.Clips[1].IsCopied);
            Assert.Equal("""{"do":"pick","id":"b","paste":false}""", Told(agent).Last());
            Assert.Empty(panel.Seen);
            m.Clear();
            await OneThread.Until(() => Told(agent).Last() == """{"do":"forget","ids":[]}""");
            agent.Answer = _ => ["""{"is":"error","code":"gone","message":"it isn't there any more"}"""];
            m.Clips[1].Take();
            await OneThread.Until(() => m.Footnote == "It isn’t there any more.");
        }, isPanel: false);
    }

    [Theory]
    [InlineData("Win+Alt+V", Modifiers.Win | Modifiers.Alt, 'V')]
    [InlineData("Ctrl+Shift+1", Modifiers.Ctrl | Modifiers.Shift, '1')]
    public void Keys(string text, Modifiers m, char key) => Assert.Equal(new Shortcut(m, key), Shortcut.Parse(text));

    [Fact]
    public void NoKeys()
    {
        foreach (var odd in new[] { "", "V", "Shift+V", "Ctrl+", "Ctrl+VV", "Hyper+V", "Ctrl+Ю", "ctrl+V", "Ctrl+v" }) Assert.Null(Shortcut.Parse(odd));
        Assert.All(RecentModel.Shortcuts, s => Assert.True(s.Length == 0 || Shortcut.Parse(s) is not null));
    }

    [Fact]
    public void HoldingTheKeys()
    {
        const Modifiers all = Modifiers.Win | Modifiers.Alt, none = Modifiers.None;
        var h = new Hold();
        // Pressed and let go: the panel stays, and the shortcut closes it
        h.Open(all, all);
        Assert.False(h.Look(all));
        Assert.False(h.Look(Modifiers.Alt));
        Assert.False(h.IsOn);
        Assert.False(h.Press());
        Assert.False(h.Look(none));
        // Held, twice more, let go one after the other
        h.Open(all, all | Modifiers.Shift);
        Assert.True(h.Press() && h.Press());
        Assert.False(h.Look(all));
        Assert.False(h.Look(Modifiers.Win));
        Assert.True(h.Look(none));
        Assert.False(h.Look(none)); // once
        // Esc before letting go
        h.Open(all, all);
        h.Press();
        h.Cancel();
        Assert.False(h.Look(none));
        // Enter with the keys still down
        h.Open(all, all);
        Assert.True(h.Enter());
        Assert.False(h.Look(Modifiers.Alt));
        Assert.True(h.Look(none));
        Assert.False(h.Enter()); // nothing is down: at once
        // A quick hand, or no shortcut at all (from the menu)
        h.Open(all, Modifiers.Alt);
        Assert.False(h.IsOn);
        h.Open(none, none);
        Assert.False(h.IsOn);
    }

    [Fact]
    public void Times()
    {
        Texts.Russian = false;
        const long M = 60_000, Now = 100_000_000_000;
        Assert.Equal(["just now", "just now", "59 min ago", "1 h ago", "yesterday", "2 days ago"], new[] { Now + M, Now, Now - 59 * M, Now - 60 * M, Now - 1440 * M, Now - 2880 * M }.Select(t => Texts.When(t, Now)));
    }
}
