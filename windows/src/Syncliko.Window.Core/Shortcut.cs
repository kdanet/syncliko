namespace Syncliko.Client;

[Flags]
public enum Modifiers { None = 0, Ctrl = 1, Alt = 2, Shift = 4, Win = 8 }

/// <summary>Keys that work in every program, such as Win+Alt+V.</summary>
public readonly record struct Shortcut(Modifiers Modifiers, char Key)
{
    /// <summary>Null: no such keys.</summary>
    public static Shortcut? Parse(string text)
    {
        var parts = text.Split('+');
        // What a letter is on the keyboard doesn't depend on the language: it goes by the Latin one.
        if (parts[^1] is not [>= 'A' and <= 'Z' or >= '0' and <= '9'] key) return null;
        var m = Modifiers.None;
        foreach (var p in parts[..^1])
        {
            if (p is not ("Ctrl" or "Alt" or "Shift" or "Win")) return null;
            m |= Enum.Parse<Modifiers>(p);
        }
        // Without one of these it would take a letter from every program.
        return (m & ~Modifiers.Shift) == 0 ? null : new Shortcut(m, key[0]);
    }
}

/// <summary>After the shortcut has opened the panel, and as long as its modifiers stay down, it works like Alt+Tab: once more goes to the next clip, letting go takes it.</summary>
public sealed class Hold
{
    enum State { None, /** The panel is open, and nothing else has happened. */ Opened, /** Letting go takes the clip. */ Picking }

    State _state;
    Modifiers _all;

    /// <summary>The modifiers haven't been let go since the panel opened.</summary>
    public bool IsOn => _state != State.None;

    /// <param name="all">Those of the shortcut.</param>
    /// <param name="held">Those that are down now. A quick hand has let go of them already.</param>
    public void Open(Modifiers all, Modifiers held) => (_all, _state) = (all, all != 0 && (held & all) == all ? State.Opened : State.None);

    /// <summary>The shortcut again. True: go to the next clip; false: close the panel.</summary>
    public bool Press()
    {
        if (_state == State.None) return false;
        _state = State.Picking;
        return true;
    }

    /// <summary>Enter. With the modifiers down it has to wait: they would turn Ctrl+V into something else. True if it does.</summary>
    public bool Enter()
    {
        if (_state == State.None) return false;
        _state = State.Picking;
        return true;
    }

    /// <summary>Esc, or the panel has closed: letting go means nothing any more.</summary>
    public void Cancel() => _state = State.None;

    /// <summary>Looked at many times a second. True: take the clip.</summary>
    public bool Look(Modifiers held)
    {
        held &= _all;
        if (_state == State.Opened && held != _all) _state = State.None;
        // All of them: one that is still down would make something else of Ctrl+V.
        if (_state != State.Picking || held != 0) return false;
        _state = State.None;
        return true;
    }
}
