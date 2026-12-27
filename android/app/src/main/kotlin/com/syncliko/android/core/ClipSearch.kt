package com.syncliko.android.core

import java.text.Normalizer

/** Finds words in clips by the rules of the other apps: anywhere in the text, whatever the case and the accents ("елка" finds "Ёлка"). */
object ClipSearch {
    private const val BEFORE = 20
    private const val AFTER = 200
    private val MARKS = Regex("\\p{Mn}+")
    private val WHITESPACE = Regex("\\s+")

    fun fold(text: String): String = Normalizer.normalize(text, Normalizer.Form.NFD).replace(MARKS, "").lowercase()

    /** On one line: a line may end within what is looked for. */
    fun oneLine(text: String): String = text.replace(WHITESPACE, " ").trim()

    /** @param needle from [fold]. */
    fun matches(item: HistoryItem, needle: String): Boolean =
        needle in fold(item.preview) || (listOfNotNull(item.from) + item.deliveredTo).any { needle in fold(it) }

    /** The words around the first place of [needle] in a whole text, or null. Takes a while for megabytes. */
    fun excerpt(text: String, needle: String): String? {
        val line = oneLine(text)
        val found = fold(line).indexOf(needle)
        if (found < 0) return null
        // Folding changes lengths, so the place is counted again in the text itself.
        var folded = 0
        var at = 0
        while (at < line.length) {
            val end = at + Character.charCount(line.codePointAt(at))
            folded += fold(line.substring(at, end)).length
            if (folded > found) break
            at = end
        }
        var from = maxOf(0, at - BEFORE)
        if (from > 0 && line[from].isLowSurrogate()) from--
        return (if (from == 0) "" else "…") + line.substring(from, minOf(line.length, at + AFTER))
    }
}
