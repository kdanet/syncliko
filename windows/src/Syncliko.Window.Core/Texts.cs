using System.Globalization;
using System.Text.RegularExpressions;

namespace Syncliko.Client;

/// <summary>All words of the window, English and Russian. The language is that of Windows.</summary>
public static partial class Texts
{
    /// <remarks>SYNCLIKO_LANGUAGE is for tests.</remarks>
    public static bool Russian { get; internal set; } = (Environment.GetEnvironmentVariable("SYNCLIKO_LANGUAGE") is { Length: > 0 } l ? l : CultureInfo.CurrentUICulture.TwoLetterISOLanguageName) == "ru";

    static string T(string en, string ru) => Russian ? ru : en;

    // The main page
    public static string AppName => "Syncliko";
    public static string AddDevice => T("Add a device", "Добавить устройство");
    public static string Pause => T("Pause syncing", "Приостановить");
    public static string Resume => T("Resume", "Продолжить");
    public static string Settings => T("Settings", "Настройки");
    public static string Back => T("Back", "Назад");
    public static string YourDevices => T("Your devices", "Ваши устройства");
    public static string ThisDevice(string name) => $"{T("This device", "Это устройство")}: {name}";
    public static string PausedHere => T("Syncing is paused on this device.", "На этом устройстве синхронизация приостановлена.");
    public static string EmptyTitle => T("One clipboard for all your devices", "Один буфер для всех устройств");
    public static string EmptyBody => T("Copy on one, paste on another. Without an account and without a server.", "Скопировали на одном, вставили на другом. Без аккаунта и сервера.");
    public static string Starting => T("Starting Syncliko…", "Запускаем Syncliko…");
    public static string NotRunning => T("Syncliko isn’t running", "Syncliko не запущен");
    public static string TryAgain => T("Try again", "Повторить");
    public static string AgentDoesNotStart => T("Its background program syncliko.exe doesn’t start. Installing Syncliko again may help.", "Не запускается фоновая программа syncliko.exe. Возможно, поможет переустановка Syncliko.");
    public static string AgentStopped => T("Its background program has stopped.", "Фоновая программа остановилась.");

    // Devices
    public static string Connected => T("Connected", "Подключено");
    public static string Overlay => T("Connected from another network", "Подключено из другой сети");
    public static string PausedThere => T("Paused there", "На нём пауза");
    public static string OffHere => T("Switched off here", "Выключено здесь");
    public static string LimitedNote => T("gets only what you send it", "получает только то, что вы ему отправите");
    public static string AddedBy(string name) => T($"added by {name}", $"добавило {name}");
    public static string MoreFor(string name) => T($"More for {name}", $"Ещё: {name}");
    public static string More => T("More", "Ещё");
    public static string SendFiles => T("Send files…", "Отправить файлы…");
    public static string StopSharing => T("Don’t share from here", "Не делиться отсюда");
    public static string ShareAgain => T("Share again", "Снова делиться");
    public static string RemoveMenu => T("Remove…", "Удалить…");
    public static string SendFolder => T("Send a folder…", "Отправить папку…");
    public static string SendTo(string name) => T($"Send to {name}", $"Отправить на {name}");

    public static string Ago(long seen, long now)
    {
        if (seen <= 0) return T("not connected yet", "ещё не подключалось");
        return (Math.Max(0, now - seen) / 60_000) switch
        {
            0 => T("here just now", "только что было здесь"),
            < 60 and var m => T($"here {m} min ago", $"было {m} мин назад"),
            < 1440 and var m => T($"here {m / 60} h ago", $"было {m / 60} ч назад"),
            var m => T($"here {m / 1440} {(m < 2880 ? "day" : "days")} ago", $"было {m / 1440} дн. назад"),
        };
    }

    public static string Devices(long n)
    {
        if (!Russian) return $"{n} device{(n == 1 ? "" : "s")}";
        var word = (n % 10, n % 100) switch { (1, not 11) => "устройство", ( >= 2 and <= 4, < 12 or > 14) => "устройства", _ => "устройств" };
        return $"{n} {word}";
    }

    // Orphans
    public static string OrphansTitle => T("Are these yours?", "Это ваши?");
    public static string OrphansBody => T("They were added by a device that has been removed, and get nothing until you say so.", "Их добавило устройство, которое удалили. Пока вы не подтвердите, они ничего не получают.");
    public static string ItsMine => T("It’s mine", "Моё");
    public static string ItsMineName(string name) => T($"{name} is mine", $"{name} — моё");

    // Files
    public static string Files => T("Files", "Файлы");
    public static string SentTo(string device) => T($"Sent to {device}", $"Отправлен на {device}");
    public static string ReceivedFrom(string device) => T($"From {device}", $"С {device}");
    public static string FilePreparing => T("Packing the folder…", "Упаковываем папку…");
    public static string FileFailed(string why) => $"{T("Failed", "Не удалось")}: {why}";
    public static string FileAsking => T("A server wants to send it", "Его хочет прислать сервер");
    public static string FileWaiting(string device) => T($"Waiting for {device}", $"Ждёт {device}");
    public static string SendAgain => T("Send again", "Отправить снова");
    public static string RemoveFromList => T("Remove from the list", "Убрать из списка");
    public static string Clear => T("Clear", "Очистить");
    public static string Accept => T("Accept", "Принять");
    public static string Cancel => T("Cancel", "Отмена");
    public static string ShowInFolder => T("Show in folder", "Показать в папке");

    public static string Size(long bytes)
    {
        string[] units = Russian ? ["Б", "КБ", "МБ", "ГБ", "ТБ"] : ["B", "KB", "MB", "GB", "TB"];
        double n = bytes;
        var u = 0;
        while (n >= 1024 && u < units.Length - 1) { n /= 1024; u++; }
        return $"{n.ToString(u == 0 || n >= 100 ? "0" : "0.#", Culture)} {units[u]}";
    }

    internal static CultureInfo Culture => CultureInfo.GetCultureInfo(Russian ? "ru" : "en");

    // Recent
    public static string Recent => T("Recent", "Недавние");
    public static string SearchClips => T("Search clips", "Поиск по скопированному");
    public static string ClearNote => T("Clear everything except pinned clips", "Очистить всё, кроме закреплённого");
    public static string Undo => T("Undo", "Вернуть");
    public static string Undoable(long n) => T($"Removed: {n}", $"Удалено: {n}");
    public static string Hidden => T("Password or code", "Пароль или код");
    public static string BlankText => T("Blank text", "Пустой текст");
    public static string ImageOf(string size) => T($"Image · {size}", $"Картинка · {size}");
    public static string FromAt(string device, string when) => T($"From {device} · {when}", $"С {device} · {when}");
    public static string ToAt(string device, string when) => T($"To {device} · {when}", $"На {device} · {when}");
    public static string CopyAgain => T("Copy", "Скопировать");
    public static string PasteIt => T("Paste", "Вставить");
    public static string CopyOnly => T("Copy without pasting", "Скопировать, не вставляя");
    public static string Pin => T("Pin", "Закрепить");
    public static string Unpin => T("Unpin", "Открепить");
    public static string Delete => T("Delete", "Удалить");
    public static string ShowSecret => T("Show", "Показать");
    public static string HideSecret => T("Hide", "Скрыть");
    public static string OpenLink => T("Open the link", "Открыть ссылку");
    public static string Preview => T("Preview", "Просмотр");
    public static string WithKeys(string what, string keys) => $"{what} ({keys})";
    public static string Pinned => T("Pinned", "Закреплено");
    public static string NothingFound => T("Nothing found", "Ничего не найдено");
    public static string RecentEmpty => T("Copy something on any of your devices and it shows up here.", "Скопируйте что-нибудь на любом устройстве, и оно появится здесь.");
    public static string RecentOff => T("Recent is off. Copies still sync; they just aren’t kept here.", "Недавние выключены. Копии по-прежнему передаются, но здесь не сохраняются.");
    public static string RecentAlone => T("No device is paired, so new copies don’t show up here.", "Нет сопряжённых устройств, поэтому новые копии здесь не появляются.");
    public static string RecentPaused => T("Syncing is paused, so new copies don’t show up here.", "Синхронизация приостановлена, поэтому новые копии здесь не появляются.");
    public static string OnlyBeginning => T("Only the beginning is shown", "Показано только начало");
    public static string Characters(long n) => T($"Characters: {n.ToString("N0", Culture)}", $"Символов: {n.ToString("N0", Culture)}");

    /// <summary>When something was copied.</summary>
    public static string When(long at, long now) => (Math.Max(0, now - at) / 60_000) switch
    {
        0 => T("just now", "только что"),
        < 60 and var m => T($"{m} min ago", $"{m} мин назад"),
        < 1440 and var m => T($"{m / 60} h ago", $"{m / 60} ч назад"),
        < 2880 => T("yesterday", "вчера"),
        var m => T($"{m / 1440} days ago", $"{m / 1440} дн. назад"),
    };

    // Removing
    public static string RemoveTitle(string name) => T($"Remove {name}?", $"Удалить {name}?");
    public static string RemoveBody => T("It keeps what it has already received. If it is in another network too, for example at work, remove it there as well.", "Полученное раньше на нём останется. Если оно есть и в другой сети, например рабочей, удалите его и там.");
    public static string Sold => T("No longer used", "Больше не пользуюсь");
    public static string Lost => T("Lost or stolen", "Потеряно или украдено");
    public static string WhichTitle => T("Which of these are yours?", "Какие из них ваши?");
    public static string WhichBody => T("Whoever has the device may have added others. What you don’t tick is removed too. Change the passwords you have copied lately.", "Тот, у кого устройство, мог добавить другие. Неотмеченные тоже будут удалены. Смените пароли, которые недавно копировали.");
    public static string Remove => T("Remove", "Удалить");
    public static string RemovedAllKnow => T("Removed. All devices know.", "Удалено. Все устройства знают.");
    public static string RemovedNotYet(IEnumerable<string> names) => $"{T("Removed. Still to hear of it", "Удалено. Ещё не знают")}: {string.Join(", ", names)}";

    // Pairing
    public static string WayPhone => T("A phone, or by invite", "Телефон или по приглашению");
    public static string WayPhoneNote => T("Shows a code to scan or to copy", "Покажет код, который можно отсканировать или скопировать");
    public static string WayNearby => T("A computer nearby", "Компьютер рядом");
    public static string WayNearbyNote => T("Both in the same local network", "Оба в одной локальной сети");
    public static string WayInvite => T("I have an invite", "У меня есть приглашение");
    public static string WayInviteNote => T("From the other device, for example a server", "С другого устройства, например с сервера");
    public static string InviteTitle => T("Paste the invite", "Вставьте приглашение");
    public static string InviteBody => T("It is the text that the other device shows. Use only invites you have just made yourself.", "Это текст, который показывает другое устройство. Пользуйтесь только приглашением, которое сами только что создали.");
    public static string InviteField => T("Invite", "Приглашение");
    public static string Continue => T("Continue", "Продолжить");
    public static string NearbyBody => T("Open “Add a device” on the other computer too. One of them waits, the other picks it from the list.", "Откройте «Добавить устройство» и на другом компьютере. Один ждёт, другой выбирает его из списка.");
    public static string LetFind => T("Let others find this computer", "Дать найти этот компьютер");
    public static string Found => T("Found", "Найдены");
    public static string Searching => T("Looking for computers…", "Ищем компьютеры…");
    public static string OneMoment => T("One moment…", "Секунду…");
    public static string WaitTitle => T("Waiting", "Ждём");
    public static string WaitBody => T("Pick this computer on the other one within 2 minutes.", "Выберите этот компьютер на другом в течение 2 минут.");
    public static string ScanTitle => T("Scan this code", "Отсканируйте код");
    public static string ScanBody => T("With Syncliko on your phone. It works once, for 5 minutes; don’t show it to others.", "В Syncliko на телефоне. Код действует один раз и 5 минут, никому его не показывайте.");
    public static string CodeTooLong => T("This invite doesn’t fit into a code. Copy it instead.", "Приглашение не помещается в код. Скопируйте его.");
    public static string CodeName => T("Pairing code", "Код для сопряжения");
    public static string CopyInvite => T("Copy invite", "Скопировать приглашение");
    public static string Copied => T("Copied", "Скопировано");
    public static string CompareTitle(string name) => T($"The same code on {name}?", $"Тот же код на {name}?");
    public static string CompareBody(long devices, bool asServer) => asServer
        ? T("It joins as a server: it gets only what you send to it.", "Подключается как сервер: получает только то, что вы ему отправите.")
        : T($"{Devices(devices)} will share the clipboard, passwords included.", $"Буфер станет общим, включая пароли: {Devices(devices)}.");
    public static string Decline => T("Decline", "Отклонить");
    public static string Pair => T("Pair", "Сопрячь");
    public static string NowConfirm(string name) => T($"Now confirm on {name}", $"Теперь подтвердите на {name}");
    public static string PairedTitle(string name) => T($"Paired with {name}", $"Сопряжено: {name}");
    public static string PairedBody => T("Copy something on either device and paste it on the other.", "Скопируйте что-нибудь на одном и вставьте на другом.");
    public static string Finish => T("Done", "Готово");
    public static string PairFailed => T("It didn’t work", "Не получилось");
    public static string StartAgain => T("Start again", "Начать сначала");

    // Settings
    public static string Autostart => T("Start with Windows", "Запускать вместе с Windows");
    public static string AutostartNote => T("Without it the clipboard is shared only while Syncliko runs.", "Иначе буфер общий, только пока Syncliko запущен.");
    public static string AutostartFailed => T("Windows didn’t allow the change.", "Windows не разрешила это изменить.");
    public static string KeepInRecent => T("Keep in Recent", "Хранить в недавних");
    public static string KeepNote => T("Pinned clips stay in any case. They are kept only on this computer, passwords included.", "Закреплённое остаётся в любом случае. Всё хранится только на этом компьютере, пароли тоже.");
    public static string Clips(int n) => n == 0 ? T("Nothing", "Ничего") : T($"{n} clips", $"{n} копий");
    public static string HidePasswords => T("Hide passwords", "Скрывать пароли");
    public static string HidePasswordsNote => T("Copies a password manager marks as secret show as “Password or code” until you reveal them.", "Копии, которые менеджер паролей пометил секретными, видны как «Пароль или код», пока вы их не откроете.");
    public static string QuickPaste => T("Quick paste", "Быстрая вставка");
    public static string QuickPasteNote => T("Opens your recent clips over any program and pastes the one you pick. Hold the keys and press the letter again to go down the list.", "Открывает недавние копии поверх любой программы и вставляет выбранную. Не отпуская клавиш, нажимайте букву ещё раз, чтобы идти вниз по списку.");
    public static string ShortcutRefused => T("Another program uses these keys. Choose others.", "Эти клавиши заняла другая программа. Выберите другие.");
    public static string ShortcutOff => T("Off", "Выключено");
    public static string Network => T("Network", "Сеть");
    public static string Leave => T("Leave the network", "Выйти из сети");
    public static string LeaveMenu => T("Leave…", "Выйти…");
    public static string LeaveTitle => T("Leave the network?", "Выйти из сети?");
    public static string LeaveBody => T("This device stops sharing the clipboard. To come back it has to be paired again.", "Общий буфер на этом устройстве выключится. Чтобы вернуться, его нужно сопрячь заново.");
    public static string LeaveButton => T("Leave", "Выйти");
    public static string StartOver => T("Start a new network", "Начать сеть заново");
    public static string StartOverMenu => T("Start over…", "Начать заново…");
    public static string StartOverTitle => T("Start a new network?", "Начать сеть заново?");
    public static string StartOverBody => T("All other devices have to be paired again. Do this if somebody else controls one of them.", "Остальные устройства придётся сопрячь заново. Это нужно, если одним из них распоряжается кто-то другой.");
    public static string StartOverButton => T("Start over", "Начать заново");
    public static string UpdatesTitle => T("Updates", "Обновления");
    public static string UpdatesAutomatic => T("Check for updates automatically", "Проверять обновления автоматически");
    public static string UpdatesNote => T("Once a day, on GitHub. It learns only which version asks.", "Раз в день на GitHub. Он узнаёт только, какая версия спрашивает.");
    public static string CheckNow => T("Check now", "Проверить");
    public static string Checking => T("Checking…", "Проверяем…");
    public static string Download => T("Download…", "Скачать…");
    public static string Newer(string v) => T($"Version {v} is available", $"Доступна версия {v}");
    public static string UpToDate => T("This is the newest version.", "Это самая новая версия.");
    public static string NotChecked => T("Not checked yet.", "Ещё не проверяли.");
    public static string CheckFailed => T("GitHub couldn’t be reached.", "Не удалось связаться с GitHub.");
    public static string About => T("About", "О программе");
    public static string Version(string v) => T($"Version {v}", $"Версия {v}");
    public static string License => T("© 2026 Danil Kuksenok. Free software under the MIT licence.", "© 2026 Danil Kuksenok. Свободная программа, лицензия MIT.");
    public static string Website => T("Website", "Сайт");

    // Windows Hello
    public static string VerifyPair => T("Add a device to your Syncliko network", "Добавить устройство в вашу сеть Syncliko");
    public static string VerifyRemove => T("Remove a device from your Syncliko network", "Удалить устройство из вашей сети Syncliko");

    /// <summary>What the agent says in English, as a sentence in the user's language. What isn't known stays English.</summary>
    public static string Say(string message) => Known(message) ?? (message.Length == 0 ? "" : char.ToUpper(message[0], Culture) + message[1..]);

    /// <summary>The same after a colon.</summary>
    public static string Why(string? message) => Known(message) ?? message ?? "";

    static string? Known(string? message) => message switch
    {
        "this isn't a Syncliko invite" => T("This isn’t a Syncliko invite.", "Это не приглашение Syncliko."),
        "the other device can't be reached" => T("The other device can’t be reached. Are both in the same network?", "Другое устройство недоступно. Оба в одной сети?"),
        "the code has expired or was used already" => T("The code has expired or was used already.", "Код устарел или уже использован."),
        "the other device is pairing with somebody else" => T("The other device is pairing with somebody else.", "Другое устройство сейчас сопрягается с кем-то ещё."),
        "declined on the other device" => T("Declined on the other device.", "Отклонено на другом устройстве."),
        "both devices already belong to different networks; let one of them leave its network first" => T("Both devices already belong to different networks. Let one of them leave its network first.", "Устройства уже состоят в разных сетях. Сначала одно из них должно выйти из своей."),
        "the check failed: somebody may be interfering. Start again with a new code" => T("The check failed: somebody may be interfering. Start again with a new code.", "Проверка не прошла: возможно, кто-то вмешивается. Начните заново, с новым кодом."),
        "the connection was lost" => T("The connection was lost.", "Связь прервалась."),
        "this device may not add others" => T("This device may not add others.", "Это устройство не может добавлять другие."),
        "this device may not change the network" => T("This device may not change the network.", "Это устройство не может менять сеть."),
        "the network has too many changes; start a new one" => T("The network has too many changes. Start a new one.", "В сети накопилось слишком много изменений. Начните новую."),
        "the device is still in; start a new network" => T("The device is still in. Start a new network.", "Устройство осталось в сети. Начните новую."),
        "no such device" => T("This device isn’t in the network any more.", "Этого устройства уже нет в сети."),
        "nothing copied yet" => T("Nothing has been copied there yet.", "Там ещё ничего не скопировано."),
        "nothing copied in this network" => T("Nothing has been copied in this network yet.", "В этой сети ещё ничего не скопировано."),
        "nothing to give" => T("There is nothing to give there.", "Там нечего отдать."),
        "paused" => T("The other device is paused.", "На другом устройстве пауза."),
        "declined" => T("Declined on the other device.", "Отклонено на другом устройстве."),
        "stopped" => AgentStopped,
        "another user's program answers instead of Syncliko" => T("Another user’s program answers instead of Syncliko.", "Вместо Syncliko отвечает программа другого пользователя."),
        "no such file" => T("The file isn’t there any more.", "Файла уже нет."),
        // These come after "Failed:".
        "cancelled" => T("cancelled", "отменено"),
        "noSpace" => T("no space left there", "там не хватает места"),
        "failed" => T("the other device gave up", "другое устройство прервало передачу"),
        "interrupted" => T("interrupted", "передача прервалась"),
        "the file changed" => T("the file changed on the way", "файл изменился во время передачи"),
        "the folder can't be packed" => T("the folder can’t be packed", "папку не удалось упаковать"),
        "it isn't there any more" => T("It isn’t there any more.", "Этого уже нет."),
        "the file arrived damaged" => T("the file arrived damaged", "файл пришёл повреждённым"),
        "the device was removed" => T("the device was removed", "устройство удалено"),
        null => null,
        _ => WithName(message),
    };

    /// <summary>Messages with something of their own in the middle.</summary>
    static string? WithName(string message)
    {
        if (Clocks().Match(message) is { Success: true } c)
            return T(message, $"Часы этого устройства и {c.Groups[1].Value} расходятся на {c.Groups[2].Value} мин. После перерыва может победить более старая копия.");
        if (TwoMachines().Match(message) is { Success: true } m)
            return T(message, $"Ключ {m.Groups[1].Value} есть на двух компьютерах. Удалите это устройство и сопрягите оба заново.");
        return null;
    }

    [GeneratedRegex(@"^The clocks of this device and (.+) are (\d+) min apart\. After a break an older copy may win\.$", RegexOptions.Singleline)]
    private static partial Regex Clocks();

    [GeneratedRegex(@"^Two machines use the key of (.+)\. Remove it and pair both again\.$", RegexOptions.Singleline)]
    private static partial Regex TwoMachines();
}
