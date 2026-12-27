using System.Globalization;
using Syncliko.Network;

namespace Syncliko.Agent;

/// <summary>All words of the agent, English and Russian. The language is that of Windows. The command line speaks English, as on Linux.</summary>
static class Words
{
    public static bool Russian { get; internal set; } = CultureInfo.CurrentUICulture.TwoLetterISOLanguageName == "ru";
    static string T(string en, string ru) => Russian ? ru : en;

    // The icon
    public static string Open => T("Open Syncliko", "Открыть Syncliko");
    public static string AddDevice => T("Add a device…", "Добавить устройство…");
    public static string Recent => T("Recent copies…", "Недавние копии…");
    public static string Pause => T("Pause", "Приостановить");
    public static string Quit => T("Quit", "Выход");
    public static string Tip(bool paused, int connected) => "Syncliko: " + (paused ? T("paused", "пауза") : connected == 0 ? T("no device connected", "нет подключённых устройств") : $"{T("connected", "подключено")}: {connected}");

    // Notifications
    public static string CopiedOn(string device) => $"{device}: {T("copied", "скопировано")}";
    public static string Image => T("An image", "Картинка");
    public static string Secret => T("A secret", "Секрет");
    public static string Take => T("Copy", "Скопировать");
    public static string Asks(string device) => T($"{device} asks for the clipboard", $"{device} просит буфер обмена");
    public static string AsksBody => T("It gets what you copied last.", "Он получит то, что вы скопировали последним.");
    public static string Give => T("Give", "Дать");
    public static string TenMinutes => T("For 10 minutes", "На 10 минут");
    public static string No => T("No", "Нет");
    public static string Copied => T("Copied", "Скопировано");
    public static string PasteYourself => T("Press Ctrl+V to paste it. This program doesn’t let Syncliko do that.", "Чтобы вставить, нажмите Ctrl+V. Эта программа не разрешает сделать это Syncliko.");
    public static string ServerFile => T("A server wants to send a file", "Сервер хочет прислать файл");
    public static string Accept => T("Accept", "Принять");
    public static string FileReceived => T("File received", "Файл получен");
    public static string ShowInFolder => T("Show in folder", "Показать в папке");
    public static string FileNotReceived => T("File not received", "Файл не получен");
    public static string Joined(string device) => T($"{device} was added to your devices", $"{device} добавлено к вашим устройствам");
    public static string JoinedBody(string by) => T($"By {by}. Not yours? Remove it in Syncliko.", $"Добавило {by}. Не ваше? Удалите его в Syncliko.");
    public static string Removed => T("This device was removed", "Это устройство удалено");
    public static string RemovedBody(string by) => T($"{by} took it out of the network. Pair it again to use it.", $"{by} исключило его из сети. Чтобы пользоваться им, сопрягите заново.");
    public static string Storm => T("Automatic sending is off for a minute", "Автоотправка выключена на минуту");
    public static string StormBody => T("Another program keeps bringing back the same copy. It may be a remote desktop or a virtual machine that shares its clipboard.", "Другая программа раз за разом возвращает ту же копию. Возможно, это удалённый рабочий стол или виртуальная машина с общим буфером.");
    public static string WrongClock(string device, long by) => T(
        $"The clocks of this device and {device} are {Math.Abs(by) / 60_000} min apart. After a break an older copy may win.",
        $"Часы этого устройства и {device} расходятся на {Math.Abs(by) / 60_000} мин. После обрыва связи может победить более старая копия.");
    public static string Cloned(string device) => T($"Two machines use the key of {device}. Remove it and pair both again.", $"Ключом {device} пользуются два компьютера. Удалите его и сопрягите оба заново.");
    public static string Newer(string version) => T($"Syncliko {version} is out", $"Вышел Syncliko {version}");
    public static string NewerBody => T("Download it and install it over this one. Your devices stay paired.", "Скачайте и установите поверх этой версии. Сопрягать устройства заново не нужно.");
    public static string ShowPage => T("Open the page", "Открыть страницу");

    /// <summary>Why a file didn't come. What isn't known stays English.</summary>
    public static string Why(string? error) => error switch
    {
        "cancelled" => T("cancelled", "отменено"),
        "interrupted" => T("interrupted", "прервано"),
        "noSpace" => T("no space left", "нет места на диске"),
        "the folder can't be packed" => T("the folder can’t be packed", "не удалось упаковать папку"),
        "the device was removed" => T("the device was removed", "устройство удалено"),
        "the file changed" => T("the file changed on the way", "файл изменился во время передачи"),
        "the file arrived damaged" => T("it arrived damaged", "пришёл повреждённым"),
        "failed" => T("something went wrong", "что-то пошло не так"),
        _ => error ?? "",
    };
}
