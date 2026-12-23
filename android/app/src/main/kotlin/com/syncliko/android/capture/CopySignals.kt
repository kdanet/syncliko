package com.syncliko.android.capture

import java.util.Locale

/**
 * Pure heuristics that decide whether an observed UI event or log line means "the user just copied
 * something". Kept free of Android types so they are unit-tested on the JVM.
 */
object CopySignals {
    /** "Copy" in the languages where it stands alone, first ("Copy link address") or last ("Link kopieren"). */
    private val copyVerbs = setOf(
        "copy", "копировать", "скопировать", "kopieren", "copier", "copiar", "copia", "kopiuj", "kopyala", "kopiëren", "kopioi", "kopiera", "kopier",
    )

    /** Languages without spaces between words: matched as a whole. */
    private val copyLabels = setOf("复制", "複製", "复制链接", "複製連結", "コピー", "リンクをコピー", "복사", "링크 복사")

    /** Labels that begin like a copy action and aren't one ("copy of the contract", "copia de seguridad" = backup). */
    private val notCopying = Regex("^(copy (of|that|cat)|copia de|copia di)\\b.*")

    private const val MAX_LABEL_LENGTH = 40
    private const val MAX_LABEL_WORDS = 5

    private fun isCopyLabel(label: String): Boolean {
        if (label.isEmpty() || label.length > MAX_LABEL_LENGTH) return false
        if (label in copyLabels) return true
        val words = label.split(' ')
        return words.size <= MAX_LABEL_WORDS && (words.first() in copyVerbs || words.last() in copyVerbs) && !notCopying.matches(label)
    }

    /** Confirmation messages ("Copied to clipboard", Samsung's "Скопировано в буфер обмена", …). */
    private val copiedConfirmations = Regex(
        "copied|скопирован|скопировано|kopiert|copié|copiado|copiato|skopiowan|kopyaland|gekopieerd|" +
            "kopierad|kopioitu|已复制|已複製|コピーしました|복사되었|복사됨",
        RegexOption.IGNORE_CASE,
    )

    private val whitespace = Regex("\\s+")

    private fun normalize(s: CharSequence?): String =
        s?.toString()?.trim()?.lowercase(Locale.ROOT)?.replace(whitespace, " ")?.trimEnd('.', '…', '!') ?: ""

    /** A click on a view whose label is a copy action. */
    fun isCopyClick(texts: List<CharSequence?>, contentDescription: CharSequence?): Boolean {
        return (texts + contentDescription).any { isCopyLabel(normalize(it)) }
    }

    /**
     * A text-selection toolbar / context menu that offers "Copy". On recent Android versions the
     * toolbar is rendered by SystemUI and tapping "Copy" emits no click event, so the engine arms
     * on the toolbar appearing and reads once it closes.
     */
    fun isSelectionMenu(texts: List<CharSequence?>): Boolean =
        texts.size in 2..12 && texts.any { isCopyLabel(normalize(it)) }

    /** A toast/snackbar/notification text confirming a copy. */
    fun isCopiedConfirmation(texts: List<CharSequence?>): Boolean =
        texts.any { text -> text != null && text.length <= 120 && copiedConfirmations.containsMatchIn(text) }

    /**
     * The same in a window of its own (a custom toast). A window reports all the text in it, so only a window with
     * nothing but the confirmation counts: any chat may contain the word "copied".
     */
    fun isCopiedWindow(texts: List<CharSequence?>): Boolean {
        val shown = texts.map(::normalize).filter { it.isNotEmpty() }
        return shown.size in 1..2 && shown.first().length <= 60 && copiedConfirmations.containsMatchIn(shown.first())
    }

    /** The system clipboard overlay (Android 13+ preview / Samsung clipboard toast window). */
    fun isClipboardOverlay(packageName: CharSequence?, className: CharSequence?): Boolean {
        val pkg = packageName?.toString() ?: return false
        val cls = className?.toString()?.lowercase(Locale.ROOT) ?: ""
        return (pkg == "com.android.systemui" || pkg.startsWith("com.samsung.android") || pkg == "android") &&
            cls.contains("clipboard")
    }

    /**
     * ClipboardService refuses to notify a background app about a clipboard change and logs it.
     * AOSP: `E ClipboardService: Denying clipboard access to <pkg>, application is not in focus …`.
     * Vendor builds word it slightly differently, so match loosely but require our package name.
     */
    fun isClipboardDenial(logLine: String, packageName: String): Boolean {
        if (!logLine.contains(packageName)) return false
        val lower = logLine.lowercase(Locale.ROOT)
        return lower.contains("clipboard") && (lower.contains("denying") || lower.contains("not in focus") || lower.contains("denied"))
    }

    /** Parses the leading epoch timestamp of a `logcat -v epoch` line, in milliseconds. */
    fun epochMillis(logLine: String): Long? =
        logLine.trimStart().substringBefore(' ').toDoubleOrNull()?.let { (it * 1000).toLong() }

    /** The process that wrote a `logcat -v epoch` line: `<epoch> <pid> <tid> <level> <tag>: …`. */
    fun pid(logLine: String): Int? {
        val fields = logLine.trimStart().split(WHITESPACE, limit = 3)
        return if (fields[0].toDoubleOrNull() == null) null else fields.getOrNull(1)?.toIntOrNull()
    }

    private val WHITESPACE = Regex("\\s+")
}
