//! What the service says in English, for the user to read. The agent (crates/cli) uses this file, too. The same as Texts.Known in windows/src/Syncliko.Window.Core.

/// In the user's language, as a sentence.
pub fn say(message: &str, russian: bool) -> String {
    let some = |en: &str, ru: &str| if russian { ru.to_owned() } else { en.to_owned() };
    match message {
        "this isn't a Syncliko invite" => some("This isn’t a Syncliko invite.", "Это не приглашение Syncliko."),
        "the other device can't be reached" => some("The other device can’t be reached. Are both in the same network?", "Другое устройство недоступно. Оба в одной сети?"),
        "the code has expired or was used already" => some("The code has expired or was used already.", "Код устарел или уже использован."),
        "the other device is pairing with somebody else" => some("The other device is pairing with somebody else.", "Другое устройство сейчас сопрягается с кем-то ещё."),
        "declined on the other device" | "declined" => some("Declined on the other device.", "Отклонено на другом устройстве."),
        "both devices already belong to different networks; let one of them leave its network first" => some("Both devices already belong to different networks. Let one of them leave its network first.", "Устройства уже состоят в разных сетях. Сначала одно из них должно выйти из своей."),
        "the check failed: somebody may be interfering. Start again with a new code" => some("The check failed: somebody may be interfering. Start again with a new code.", "Проверка не прошла: возможно, кто-то вмешивается. Начните заново, с новым кодом."),
        "the connection was lost" => some("The connection was lost.", "Связь прервалась."),
        "this device may not add others" => some("This device may not add others.", "Это устройство не может добавлять другие."),
        "this device may not change the network" => some("This device may not change the network.", "Это устройство не может менять сеть."),
        "the network has too many changes; start a new one" => some("The network has too many changes. Start a new one.", "В сети накопилось слишком много изменений. Начните новую."),
        "the device is still in; start a new network" => some("The device is still in. Start a new network.", "Устройство осталось в сети. Начните новую."),
        "no such device" => some("This device isn’t in the network any more.", "Этого устройства уже нет в сети."),
        "no such file" => some("The file isn’t there any more.", "Файла уже нет."),
        "it isn't in Recent any more" => some("This copy isn’t in Recent any more.", "Этой копии уже нет в недавних."),
        "stopped" | "the service stopped" => some("Syncliko has stopped.", "Syncliko остановлен."),
        "the service doesn’t start" => some("The service doesn’t start.", "Служба не запускается."),
        // These come after "Failed:".
        "cancelled" => some("cancelled", "отменено"),
        "noSpace" => some("no space left", "не хватает места"),
        "failed" => some("the other device gave up", "другое устройство прервало передачу"),
        "interrupted" => some("interrupted", "передача прервалась"),
        "the file changed" | "changed" => some("the file changed on the way", "файл изменился во время передачи"),
        "unreadable" => some("the file can’t be read there", "файл там не читается"),
        "the file arrived damaged" => some("it arrived damaged", "пришёл повреждённым"),
        "notZipped" => some("the folder can’t be packed", "папку не удалось упаковать"),
        m if russian => with_name(m).unwrap_or_else(|| m.to_owned()),
        m => m.to_owned(),
    }
}

/// Messages with something of their own in the middle.
fn with_name(m: &str) -> Option<String> {
    if let Some((name, min)) = m.strip_prefix("The clocks of this device and ").and_then(|r| r.strip_suffix(" min apart. After a break an older copy may win.")).and_then(|r| r.rsplit_once(" are ")) {
        return Some(format!("Часы этого устройства и {name} расходятся на {min} мин. После перерыва может победить более старая копия."))
    }
    let name = m.strip_prefix("Two machines use the key of ")?.strip_suffix(". Remove it and pair both again.")?;
    Some(format!("Ключ {name} есть на двух компьютерах. Удалите это устройство и сопрягите оба заново."))
}
